import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:nexora_app/core/l10n.dart';
import 'package:nexora_app/data/sync/firebase_auth_service.dart';
import 'package:nexora_app/ui/widgets/quick_tour_sheet.dart';

void main() {
  group('Batch 2 Auth & Quick Tour', () {
    testWidgets('showQuickTourSheet walks through all 4 Arabic steps and closes',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Directionality(
            textDirection: TextDirection.rtl,
            child: Builder(
              builder: (ctx) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () => showQuickTourSheet(ctx),
                    child: const Text('فتح الجولة'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('فتح الجولة'));
      await tester.pumpAndSettle();

      expect(find.text('الحسابات والديون بدقة كاملة'), findsOneWidget);
      expect(find.text('تخطي'), findsOneWidget);

      await tester.tap(find.text('التالي'));
      await tester.pumpAndSettle();
      expect(find.text('نقطة البيع والمخزون الفوري'), findsOneWidget);

      await tester.tap(find.text('التالي'));
      await tester.pumpAndSettle();
      expect(find.text('أمان تام: تراجع ونسخ احتياطي'), findsOneWidget);

      await tester.tap(find.text('التالي'));
      await tester.pumpAndSettle();
      expect(find.text('الدعم السريع والإعدادات'), findsOneWidget);
      expect(find.text('ابدأ الاستخدام'), findsOneWidget);

      await tester.tap(find.text('ابدأ الاستخدام'));
      await tester.pumpAndSettle();
      expect(find.text('الدعم السريع والإعدادات'), findsNothing);
    });

    testWidgets('showQuickTourSheet supports English locale and Skip action',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: const [AppLocalizations.delegate],
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () => showQuickTourSheet(ctx),
                  child: const Text('Open Tour'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Tour'));
      await tester.pumpAndSettle();

      expect(find.text('Accurate Accounts & Debts'), findsOneWidget);
      expect(find.text('Skip'), findsOneWidget);
      expect(find.text('Next'), findsOneWidget);

      await tester.tap(find.text('Skip'));
      await tester.pumpAndSettle();
      expect(find.text('Accurate Accounts & Debts'), findsNothing);
    });

    test('FirebaseAuthRest guards email verification and delete without session',
        () async {
      expect(FirebaseAuthRest.hasAccountSession, isFalse);

      final sent = await FirebaseAuthRest.sendEmailVerification();
      expect(sent, isFalse);

      final verified = await FirebaseAuthRest.fetchEmailVerified();
      expect(verified, isNull);

      final deleted = await FirebaseAuthRest.deleteAccount();
      expect(deleted, isFalse);
      expect(
        FirebaseAuthRest.lastDeleteAccountError,
        isIn(<String>['NO_API_KEY', 'NO_AUTH_SESSION']),
      );
    });
  });
}
