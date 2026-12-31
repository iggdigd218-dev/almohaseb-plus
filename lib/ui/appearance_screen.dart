// شاشة المظهر المستقلة: حجم الخط، اللغة، والأصوات/الاهتزاز.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/desktop.dart';
import '../core/l10n.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import 'desktop_widgets.dart';

/// بطاقة اختيار لغة التطبيق (العربية / English) مع حفظ فوري في SharedPreferences وتطبيق الاتجاه RTL/LTR دون إعادة تشغيل.
class LanguageSelectorCard extends ConsumerWidget {
  const LanguageSelectorCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final currentLocale = ref.watch(appLocaleProvider);
    final isEn = currentLocale.languageCode.toLowerCase().startsWith('en');
    final l10n = AppLocalizations.of(context);
    final primary = AppColors.primaryOf(context);

    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      key: const ValueKey('settings_language_card'),
      decoration: BoxDecoration(
        color: isDark ? AppColors.dSurface : Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: Theme.of(context).dividerColor.withValues(alpha: 0.45),
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.language_rounded, color: primary, size: 21),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    l10n.languageLabel,
                    style: const TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 14.5,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: primary.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    isEn ? 'English' : 'العربية',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                      color: primary,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    key: const ValueKey('lang_option_ar'),
                    onPressed: () async {
                      Sfx.tap();
                      await saveAppLocale(ref, const Locale('ar'));
                    },
                    style: OutlinedButton.styleFrom(
                      backgroundColor:
                          !isEn ? primary.withValues(alpha: 0.12) : null,
                      side: BorderSide(
                        color: !isEn
                            ? primary
                            : Theme.of(context).dividerColor,
                        width: !isEn ? 1.6 : 1,
                      ),
                    ),
                    icon: Icon(
                      !isEn
                          ? Icons.check_circle_rounded
                          : Icons.circle_outlined,
                      size: 18,
                      color: !isEn ? primary : AppColors.text3Of(context),
                    ),
                    label: Text(
                      'العربية',
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        color: !isEn ? primary : AppColors.textOf(context),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: OutlinedButton.icon(
                    key: const ValueKey('lang_option_en'),
                    onPressed: () async {
                      Sfx.tap();
                      await saveAppLocale(ref, const Locale('en'));
                    },
                    style: OutlinedButton.styleFrom(
                      backgroundColor:
                          isEn ? primary.withValues(alpha: 0.12) : null,
                      side: BorderSide(
                        color: isEn
                            ? primary
                            : Theme.of(context).dividerColor,
                        width: isEn ? 1.6 : 1,
                      ),
                    ),
                    icon: Icon(
                      isEn
                          ? Icons.check_circle_rounded
                          : Icons.circle_outlined,
                      size: 18,
                      color: isEn ? primary : AppColors.text3Of(context),
                    ),
                    label: Text(
                      'English',
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        color: isEn ? primary : AppColors.textOf(context),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class ThemeModeSelectorCard extends ConsumerWidget {
  const ThemeModeSelectorCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final currentMode = ref.watch(themeModeProvider);
    final primary = AppColors.primaryOf(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  currentMode == ThemeMode.dark
                      ? Icons.dark_mode_rounded
                      : (currentMode == ThemeMode.system
                          ? Icons.brightness_auto_rounded
                          : Icons.light_mode_rounded),
                  color: primary,
                  size: 21,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    context.tr('وضع المظهر (النهاري / الليلي)', 'Theme Mode (Light / Dark)'),
                    style: const TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 15,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            RadioListTile<ThemeMode>(
              contentPadding: EdgeInsets.zero,
              dense: true,
              value: ThemeMode.light,
              groupValue: currentMode,
              secondary: const Icon(
                Icons.light_mode_rounded,
                color: Color(0xFFD97706),
              ),
              title: Text(
                context.tr('الوضع النهاري (فاتح دائماً)', 'Light Mode (Always Light)'),
                style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5),
              ),
              subtitle: Text(
                context.tr('ثابت ومستقل تماماً عن إعدادات الجهاز', 'Fixed light mode regardless of device setting'),
                style: const TextStyle(fontSize: 11.5),
              ),
              onChanged: (v) async {
                if (v == null) return;
                Sfx.tap();
                await saveAppThemeMode(ref, v);
              },
            ),
            const Divider(height: 1),
            RadioListTile<ThemeMode>(
              contentPadding: EdgeInsets.zero,
              dense: true,
              value: ThemeMode.dark,
              groupValue: currentMode,
              secondary: const Icon(
                Icons.dark_mode_rounded,
                color: Color(0xFF6366F1),
              ),
              title: Text(
                context.tr('الوضع الليلي (داكن دائماً)', 'Dark Mode (Always Dark)'),
                style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5),
              ),
              subtitle: Text(
                context.tr('مريح للعين في الإضاءة المنخفضة بشكل دائم', 'Easy on the eyes in low light'),
                style: const TextStyle(fontSize: 11.5),
              ),
              onChanged: (v) async {
                if (v == null) return;
                Sfx.tap();
                await saveAppThemeMode(ref, v);
              },
            ),
            const Divider(height: 1),
            RadioListTile<ThemeMode>(
              contentPadding: EdgeInsets.zero,
              dense: true,
              value: ThemeMode.system,
              groupValue: currentMode,
              secondary: Icon(
                Icons.brightness_auto_rounded,
                color: primary,
              ),
              title: Text(
                context.tr('حسب إعدادات الجهاز (تلقائي)', 'Follow Device Setting (Auto)'),
                style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5),
              ),
              subtitle: Text(
                context.tr('يتبع وضع النظام (نهاري أو ليلي) تلقائياً', 'Automatically follows system light/dark mode'),
                style: const TextStyle(fontSize: 11.5),
              ),
              onChanged: (v) async {
                if (v == null) return;
                Sfx.tap();
                await saveAppThemeMode(ref, v);
              },
            ),
          ],
        ),
      ),
    );
  }
}

class AppearanceScreen extends ConsumerWidget {
  const AppearanceScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final st = ref.watch(settingsProvider).valueOrNull ?? {};
    final isDesktop = isDesktopLayout(context);
    final list = ListView(
      padding: EdgeInsets.all(isDesktop ? 24 : 14),
      children: [
        if (isDesktop)
          DesktopPageHeader(
            icon: Icons.palette_outlined,
            title: context.tr('المظهر واللغة', 'Appearance & Language'),
            subtitle: context.tr('اللغة والمظهر وحجم الخط والأصوات', 'Language, theme, font size & sounds'),
          ),
        const LanguageSelectorCard(),
        const SizedBox(height: 12),
        const ThemeModeSelectorCard(),
          const SizedBox(height: 12),
          Container(
            decoration: BoxDecoration(
              color: Theme.of(context).brightness == Brightness.dark
                  ? AppColors.dSurface
                  : Colors.white,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: Theme.of(context).dividerColor.withValues(alpha: 0.45),
              ),
            ),
            child: Column(
              children: [
                SwitchListTile(
                  secondary: const Icon(Icons.format_size),
                  title: Text(context.tr('خط أكبر في لوحة التحكم', 'Larger Text in Dashboard')),
                  subtitle: null,
                  value: (st['bigText'] ?? '1') == '1',
                  onChanged: (v) async {
                    await ref
                        .read(repoProvider)
                        .setSetting('bigText', v ? '1' : '0');
                    ref.invalidate(settingsProvider);
                  },
                ),
                const Divider(height: 1),
                // (دفعة 58 — متطلب 7) الوضع الصامت الشامل: يكتم كل الأصوات
                // والاهتزازات وحتى صوت إشعارات النظام الخارجية بمفتاح واحد.
                SwitchListTile(
                  secondary: const Icon(Icons.volume_off_outlined),
                  title: Text(context.tr('الوضع الصامت', 'Silent Mode')),
                  subtitle: null,
                  value: (st['sfxMute'] ?? '0') == '1',
                  onChanged: (v) async {
                    await ref
                        .read(repoProvider)
                        .setSetting('sfxMute', v ? '1' : '0');
                    Sfx.applySettings(
                      sound: (st['sfxSound'] ?? '1') == '1',
                      haptic: (st['sfxHaptic'] ?? '1') == '1',
                      mute: v,
                    );
                    if (!v) Sfx.pop();
                    ref.invalidate(settingsProvider);
                  },
                ),
                const Divider(height: 1),
                SwitchListTile(
                  secondary: const Icon(Icons.volume_up_outlined),
                  title: Text(context.tr('الأصوات', 'Sounds')),
                  subtitle: null,
                  value: (st['sfxSound'] ?? '1') == '1',
                  onChanged: (v) async {
                    await ref
                        .read(repoProvider)
                        .setSetting('sfxSound', v ? '1' : '0');
                    Sfx.applySettings(
                        sound: v, haptic: (st['sfxHaptic'] ?? '1') == '1');
                    if (v) Sfx.pop();
                    ref.invalidate(settingsProvider);
                  },
                ),
                const Divider(height: 1),
                SwitchListTile(
                  secondary: const Icon(Icons.vibration_outlined),
                  title: Text(context.tr('الاهتزاز', 'Vibration')),
                  subtitle: null,
                  value: (st['sfxHaptic'] ?? '1') == '1',
                  onChanged: (v) async {
                    await ref
                        .read(repoProvider)
                        .setSetting('sfxHaptic', v ? '1' : '0');
                    Sfx.applySettings(
                        sound: (st['sfxSound'] ?? '1') == '1', haptic: v);
                    if (v) Sfx.success();
                    ref.invalidate(settingsProvider);
                  },
                ),
              ],
            ),
          ),

        ],
    );
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      backgroundColor: isDark ? AppColors.dBg : Colors.white,
      appBar: AppBar(
        backgroundColor: isDark ? AppColors.dSurface : Colors.white,
        surfaceTintColor: Colors.transparent,
        title: Text(context.tr('المظهر واللغة')),
      ),
      body: isDesktop
          ? Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 920),
                child: list,
              ),
            )
          : list,
    );
  }
}
