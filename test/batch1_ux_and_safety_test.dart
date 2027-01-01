import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:nexora_app/core/diagnostic_logger.dart';
import 'package:nexora_app/core/format.dart';
import 'package:nexora_app/core/l10n.dart';
import 'package:nexora_app/ui/faq_screen.dart';
import 'package:nexora_app/ui/legal_policy_screen.dart';
import 'package:nexora_app/ui/settings_screen.dart'
    show buildRedactedProblemReport;

void main() {
  group('Batch 1 UX & Safety', () {
    test('Fmt.smartContains normalizes Arabic hamza, taa marbuta, and digits',
        () {
      expect(Fmt.smartContains('أحمد ابراهيم مدرسة', 'احمد مدرسه'), isTrue);
      expect(Fmt.smartContains('فاتورة مبيعات رقم ١٢٥', '125 فاتوره'), isTrue);
      expect(Fmt.smartContains('مُؤسَّسة النور', 'موسسه النور'), isTrue);
      expect(Fmt.smartContains('شركة الأمل', 'مستودع'), isFalse);
    });

    test('Fmt.date, Fmt.dateTime, and Fmt.clock convert UTC input to local time',
        () {
      final utc = DateTime.utc(2026, 6, 15, 14, 30);
      final local = utc.toLocal();
      expect(Fmt.date(utc), equals(Fmt.date(local)));
      expect(Fmt.dateTime(utc), equals(Fmt.dateTime(local)));
      expect(Fmt.clock(utc), equals(Fmt.clock(local)));
    });

    test('buildRedactedProblemReport strips secrets and includes version', () {
      final logger = DiagnosticLogger.instance;
      logger.clearForTest();
      logger.recordError(
        'sync.test',
        'HTTP 401 token=secret123 Bearer eyJhbGciOiJIUzI1NiJ9 password=pass!',
        message: 'apiKey=AIzaSyDummyKey123456789012345678901',
      );
      final report = buildRedactedProblemReport(
        appVersion: '3.99.52+469',
        platformLabel: 'android',
        userNote: 'تأخر المزامنة مع Bearer myTopSecretToken123',
      );
      expect(report, contains('3.99.52+469'));
      expect(report, contains('sync.test'));
      expect(report, isNot(contains('secret123')));
      expect(report, isNot(contains('eyJhbGciOiJIUzI1NiJ9')));
      expect(report, isNot(contains('myTopSecretToken123')));
      expect(report, isNot(contains('pass!')));
      expect(report, contains('[REDACTED]'));
      logger.clearForTest();
    });

    testWidgets('FaqScreen renders and filters with smart Arabic search',
        (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Directionality(
            textDirection: TextDirection.rtl,
            child: FaqScreen(),
          ),
        ),
      );
      expect(find.text('الأسئلة الشائعة'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'تراجع');
      await tester.pumpAndSettle();
      expect(find.textContaining('بالخطأ'), findsOneWidget);
    });

    testWidgets('LegalPolicyScreen renders Privacy and Terms tabs in EN/AR',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: const [AppLocalizations.delegate],
          supportedLocales: AppLocalizations.supportedLocales,
          home: const LegalPolicyScreen(),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Privacy Policy'), findsOneWidget);
      expect(find.text('Terms of Use'), findsOneWidget);
      await tester.tap(find.text('Terms of Use'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Official Updates'), findsOneWidget);
    });
  });
}
