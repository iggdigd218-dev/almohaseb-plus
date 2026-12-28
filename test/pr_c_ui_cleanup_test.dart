// اختبارات PR-C — v3.99.21+436 (Notes #5, #6, #7 Part 1, #8):
// - فصل تام بين الدرج الأيمن وقائمة الإدارة اليسرى (صفر تكرار + إزالة التقارير من الدرج).
// - توحيد التحديثات داخل «جهاز العمل والتحديثات» فقط وعدم بقاء مؤشر التحميل عالقاً.
// - صف جاهزية الإشعارات الذكي المختصر (مفعّلة / ينقصها إعداد واحد / إعدادان).
// - إزالة بطاقة اللغة من أعلى الإعدادات وإزالة «معاينة الأصوات والاهتزازات».
// - وضوح شاشة إدارة الأجهزة: زر «إضافة جهاز»، عدّاد «5 من 10 أجهزة»، بطاقة مضغوطة بشارة دور قابلة للنقر وتفاصيل الجهاز.
// - نقل أيقونة المشاركة في AccountForm إلى قائمة «إشعار السندات تلقائياً» داخل النموذج.

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/core/accounting.dart';
import 'package:nexora_app/core/app_version.dart';
import 'package:nexora_app/core/l10n.dart';
import 'package:nexora_app/core/models.dart';
import 'package:nexora_app/data/providers.dart';
import 'package:nexora_app/data/sync/subscription_guard.dart';
import 'package:nexora_app/data/update_service.dart';
import 'package:nexora_app/ui/account_form.dart';
import 'package:nexora_app/ui/devices_screen.dart';
import 'package:nexora_app/ui/home_shell.dart';
import 'package:nexora_app/ui/update_section.dart';
import 'package:nexora_app/ui/widgets/notification_readiness_row.dart';

class _FakeUpdateService extends UpdateService {
  final Future<UpdateInfo> Function() onCheck;
  _FakeUpdateService(this.onCheck);

  @override
  Future<UpdateInfo> check() => onCheck();
}

void main() {
  group('Note #6 — Side menu deduplication & unified Updates', () {
    test('الدرج الأيمن وقائمة الإدارة اليسرى بلا أي تقاطع أو تكرار للتقارير', () {
      final allowed = DrawerItems.of(
        isOwner: true,
        workspaceMode: 'owner',
        accountingMode: true,
      );
      final rightOps = DrawerItems.rightDrawerOperationalScreens(allowed).toSet();
      final leftSys = DrawerItems.systemMenuScreens(allowed: allowed).toSet();

      expect(rightOps.intersection(leftSys), isEmpty);
      expect(rightOps.contains(AppScreen.reports), isFalse);
      expect(leftSys, containsAll([
        AppScreen.group,
        AppScreen.backup,
        AppScreen.trash,
        AppScreen.activity,
        AppScreen.settings,
      ]));

      final homeSrc = File('lib/ui/home_shell.dart').readAsStringSync();
      final settingsSrc = File('lib/ui/settings_screen.dart').readAsStringSync();
      final appearanceSrc = File('lib/ui/appearance_screen.dart').readAsStringSync();

      // شاشة التحديثات موحّدة (DeviceAndUpdatesScreen) وتُفتح من القائمة الجانبية «التحديثات»
      expect(homeSrc, isNot(contains('UpdateSection()')));
      expect(RegExp(r'const UpdateSection\(\)').allMatches(settingsSrc).length, 1);

      // اللغة في «المظهر واللغة» فقط، ومعاينة الأصوات محذوفة
      expect(settingsSrc, isNot(contains('LanguageSelectorCard')));
      expect(appearanceSrc, isNot(contains('معاينة الأصوات والاهتزازات')));
      expect(appearanceSrc, contains('LanguageSelectorCard'));

      // إزالة النصوص الإنجليزية الدخيلة من الإعدادات
      expect(settingsSrc, isNot(contains('POS Master PIN')));
      expect(settingsSrc, isNot(contains('v2_immutable')));
      expect(settingsSrc, isNot(contains('المساعد الذكي (Gemini)')));
      expect(homeSrc, isNot(contains('المساعد الذكي (Gemini)')));
      expect(homeSrc, contains("context.tr('المساعد الذكي')"));
    });

    testWidgets('بطاقة UpdateSection لا تُبقي مؤشر التحميل عالقاً بعد اكتمال الفحص',
        (tester) async {
      final completer = Completer<UpdateInfo>();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            updateServiceProvider.overrideWithValue(
              _FakeUpdateService(() => completer.future),
            ),
          ],
          child: const MaterialApp(
            home: Directionality(
              textDirection: TextDirection.rtl,
              child: Scaffold(body: UpdateSection()),
            ),
          ),
        ),
      );

      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      completer.complete(
        UpdateInfo(
          status: UpdateStatus.upToDate,
          current: AppSemVer.current,
          latest: AppSemVer.current,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('التطبيق محدَّث'), findsOneWidget);
    });
  });

  group('Note #5 — Smart compact NotificationReadinessRow', () {
    testWidgets('يعرض سطراً أخضر واحداً عند تفعيل الأذونات الثلاثة', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Directionality(
            textDirection: TextDirection.rtl,
            child: Scaffold(
              body: NotificationReadinessRow(
                notificationsGranted: true,
                batteryExempt: true,
                exactAlarmOk: true,
                checking: false,
                onRefresh: () async {},
                onRequestNotifications: () async {},
                onRequestBatteryExempt: () async {},
                onOpenExactAlarm: () async {},
              ),
            ),
          ),
        ),
      );

      expect(find.text('جاهزية الإشعارات في الخلفية: مفعّلة'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('notification_readiness_compact_row')));
      await tester.pumpAndSettle();
      expect(find.text('إذن إشعارات النظام'), findsOneWidget);
      expect(find.text('استثناء تحسينات البطارية'), findsOneWidget);
      expect(find.text('المنبّهات الدقيقة'), findsOneWidget);
    });

    testWidgets('يعرض سطر تحذير هادئ بالعدد الناقص ويفتح التفاصيل عند النقر',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Directionality(
            textDirection: TextDirection.rtl,
            child: Scaffold(
              body: NotificationReadinessRow(
                notificationsGranted: true,
                batteryExempt: false,
                exactAlarmOk: true,
                checking: false,
                onRefresh: () async {},
                onRequestNotifications: () async {},
                onRequestBatteryExempt: () async {},
                onOpenExactAlarm: () async {},
              ),
            ),
          ),
        ),
      );

      expect(find.text('جاهزية الإشعارات: ينقصها إعداد واحد'), findsOneWidget);
      expect(
        NotificationReadinessRow.missingSummaryText(2),
        'جاهزية الإشعارات: ينقصها إعدادان',
      );
      await tester.tap(find.byKey(const ValueKey('notification_readiness_compact_row')));
      await tester.pumpAndSettle();
      expect(find.text('استثناء'), findsOneWidget);
    });
  });

  group('Note #8 — Group Management & AccountForm', () {
    test('تنسيق عدّاد المقاعد وزر إضافة جهاز وإزالة السطر المساعد', () {
      final gmSrc = File('lib/ui/group_management_screen.dart').readAsStringSync();
      final trialSrc = File('lib/ui/trial_ui.dart').readAsStringSync();
      expect(gmSrc, contains("context.tr('إضافة جهاز')"));
      expect(gmSrc, isNot(contains('العداد العلوي يشمل جميع أجهزة المنشأة النشطة')));
      expect(trialSrc, contains(r'\u2066$connected\u2069 من \u2066$maxSeats\u2069 أجهزة'));
    });

    testWidgets('بطاقة العضو المضغوطة: سطران بلا بصمة أو زر تعيين ضخم، وشارة الدور تفتح الصلاحيات',
        (tester) async {
      var permsOpened = false;
      final now = DateTime.now().toIso8601String();
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('ar'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: const [
            AppLocalizations.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          home: Directionality(
            textDirection: TextDirection.rtl,
            child: Scaffold(
              body: DeviceCard(
                data: {
                  'id': 'DEVICE-ABCDEFGH123456',
                  'name': 'أحمد الكاشير',
                  'platform': 'android',
                  'is_owner': 0,
                  'user_role': 'cashier',
                  'last_seen_at': now,
                  'last_sync_at': now,
                },
                users: const <AppUser>[],
                isSelf: false,
                isOwnerDevice: false,
                canManageMembers: true,
                onAssign: (_) async {},
                onRename: () {},
                onRevoke: () {},
                onRestore: () {},
                onExpel: () {},
                onPermissions: () => permsOpened = true,
              ),
            ),
          ),
        ),
      );

      expect(find.textContaining('تعيين الدور والصلاحيات'), findsNothing);
      expect(find.textContaining('DEVICE-'), findsNothing);
      expect(find.text('أحمد الكاشير'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('device_role_badge_DEVICE-ABCDEFGH123456')));
      await tester.pump();
      expect(permsOpened, isTrue);

      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('تفاصيل الجهاز'));
      await tester.pumpAndSettle();
      expect(find.text('DEVICE-ABCDEFGH123456'), findsOneWidget);
    });

    testWidgets('AccountForm: إشعار السندات تلقائياً داخل النموذج وبلا أيقونة مشاركة في الشريط العلوي',
        (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            currenciesProvider.overrideWith((ref) async => const <CurrencyDef>[]),
            customAccountCategoriesProvider.overrideWithValue(const <String>[]),
            subscriptionProvider.overrideWith(
              (ref) async => const SubscriptionState(
                status: 'active',
                planType: 'enterprise',
                maxDevices: 10,
                createdAtMs: 1000,
                expiresAtMs: 9999999999999,
                isActive: true,
                deviceFingerprint: 'test-fp',
                serverNowMs: 2000,
              ),
            ),
          ],
          child: const MaterialApp(
            home: Directionality(
              textDirection: TextDirection.rtl,
              child: Scaffold(
                body: AccountFormScreen(embedded: true),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.share_outlined), findsNothing);
      expect(find.byIcon(Icons.share_rounded), findsNothing);
      expect(
        find.byKey(const ValueKey('account_form_share_dropdown')),
        findsOneWidget,
      );
      expect(find.text('إشعار السندات تلقائياً'), findsOneWidget);
      expect(find.text('بدون مشاركة'), findsOneWidget);
    });
  });
}
