import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:almohaseb_plus/core/accounting_settings.dart';
import 'package:almohaseb_plus/core/app_error_mapper.dart';
import 'package:almohaseb_plus/core/format.dart';
import 'package:almohaseb_plus/core/l10n.dart';
import 'package:almohaseb_plus/core/words.dart';
import 'package:almohaseb_plus/services/floating_pos_overlay.dart';
import 'package:almohaseb_plus/ui/logout_flow.dart';
import 'package:almohaseb_plus/ui/onboarding_screen.dart';
import 'package:almohaseb_plus/ui/trial_ui.dart';

class _FakeQuickPosLink implements QuickPosLink {
  final StreamController<Object?> _ctrl = StreamController<Object?>.broadcast();
  @override
  Stream<Object?> get replies => _ctrl.stream;
  @override
  Future<void> send(Map<String, Object?> message) async {
    if (message['op'] == 'hello') {
      _ctrl.add(<String, Object?>{
        'rid': message['rid'],
        'ok': true,
        'symbol': r'$',
        'lang': 'en',
      });
    } else if (message['op'] == 'lookup') {
      _ctrl.add(<String, Object?>{
        'rid': message['rid'],
        'ok': true,
        'items': <Object?>[],
      });
    }
  }
}

void main() {
  group('English Localization Core', () {
    test('AppLocalizations resolves direction and translates key phrases', () {
      final en = AppLocalizations.byBool(true);
      final ar = AppLocalizations.byBool(false);

      expect(en.isEn, isTrue);
      expect(en.textDirection, TextDirection.ltr);
      expect(ar.isEn, isFalse);
      expect(ar.textDirection, TextDirection.rtl);

      // Core UI labels translate to English without leaving Arabic
      final keys = <String>[
        'المحاسب',
        'المظهر واللغة',
        'بيانات المؤسسة',
        'الفواتير والبيع',
        'الأمان',
        'النظام والمزامنة',
        'إعدادات المحاسبة',
        'الإعدادات والنظام',
        'المبيعات',
        'المشتريات',
        'الموردون',
        'العملاء',
        'التقارير',
        'المخازن والتحويلات',
        'الصناديق والمصروفات',
        'الموظفون والرواتب',
        'النسخ الاحتياطي',
        'الدردشة',
        'سجل النشاط',
        'الإعدادات',
      ];
      final arRe = RegExp(r'[\u0600-\u06FF]');
      for (final k in keys) {
        final translated = en.text(k);
        expect(translated, isNot(equals(k)), reason: 'Key not translated: $k');
        expect(arRe.hasMatch(translated), isFalse,
            reason: 'Arabic leaked in English translation of "$k": $translated');
        expect(ar.text(k), equals(k), reason: 'Arabic default changed for: $k');
      }

      // Dynamic pattern matching
      expect(en.text('12 حركة'), equals('12 moves'));
      expect(en.text('5 عملية'), equals('5 transactions'));
      expect(en.text('عدد العمليات: 8'), equals('Transactions: 8'));
      expect(en.text('عدد الفواتير: 3'), equals('Invoices: 3'));
      expect(en.text('المرتجعات: 1'), equals('Returns: 1'));
      expect(en.text('المنشأة: Test'), equals('Workspace: Test'));
    });

    test('Fmt, words, accounting settings, and error helpers support isEn while preserving Arabic default', () {
      final date = DateTime(2026, 3, 15);
      expect(Fmt.month(date, isEn: true), contains('Mar'));
      expect(Fmt.day(date, isEn: true), contains('15'));
      expect(
        Fmt.relative(DateTime.now().subtract(const Duration(minutes: 5)), isEn: true),
        contains('ago'),
      );
      expect(
        Fmt.relative(DateTime.now().subtract(const Duration(minutes: 5))),
        contains('منذ'),
      );

      expect(numberToWordsEn(125).toLowerCase(), contains('hundred'));
      expect(tafqeetEn(10, currencyName: 'USD'), contains('Ten'));

      expect(fiscalMonthName(1, isEn: true), equals('January'));
      expect(roundingModeLabelAr('nearest_int', isEn: true),
          isNot(equals(roundingModeLabelAr('nearest_int'))));
      expect(paperSizeLabelAr('80mm', isEn: true), isNotEmpty);

      final enErr = AppErrorMapper.toUserFriendlyMessage('network error', null, true);
      final arErr = AppErrorMapper.toUserFriendlyMessage('network error');
      expect(RegExp(r'[\u0600-\u06FF]').hasMatch(enErr), isFalse);
      expect(RegExp(r'[\u0600-\u06FF]').hasMatch(arErr), isTrue);

      expect(
        RegExp(r'[\u0600-\u06FF]').hasMatch(formatTrialRemaining(const Duration(days: 3, hours: 2), isEn: true)),
        isFalse,
      );
      expect(
        RegExp(r'[\u0600-\u06FF]').hasMatch(formatTrialRemaining(const Duration(days: 3, hours: 2))),
        isTrue,
      );

      expect(
        RegExp(r'[\u0600-\u06FF]').hasMatch(formatLogoutRequestError('SocketException', isEn: true)),
        isFalse,
      );
      expect(
        RegExp(r'[\u0600-\u06FF]').hasMatch(formatLogoutRequestError('SocketException')),
        isTrue,
      );

      expect(
        RegExp(r'[\u0600-\u06FF]').hasMatch(classifyOnboardingAuthError('TOO_MANY_ATTEMPTS_TRY_LATER', isEn: true)),
        isFalse,
      );
      expect(
        RegExp(r'[\u0600-\u06FF]').hasMatch(classifyOnboardingAuthError('TOO_MANY_ATTEMPTS_TRY_LATER')),
        isTrue,
      );
    });
  });

  group('Static Localization Guards', () {
    test('No hardcoded UI TextDirection.rtl leaks remain in lib/ui/', () {
      final uiDir = Directory('lib/ui');
      final leaks = <String>[];
      for (final entity in uiDir.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final lines = entity.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i];
          if (line.trimLeft().startsWith('//')) continue;
          if (!line.contains('TextDirection.rtl')) continue;
          if (line.contains('pw.TextDirection.rtl')) continue;
          // Allow default parameter on Canvas helper
          if (line.contains('TextDirection textDirection = TextDirection.rtl')) continue;
          leaks.add('${entity.path}:${i + 1}: ${line.trim()}');
        }
      }
      expect(leaks, isEmpty, reason: 'Hardcoded UI TextDirection.rtl found:\n${leaks.join('\n')}');
    });

    test('Every single-argument .tr literal in lib/ resolves to an English translation', () {
      final l10nSrc = File('lib/core/l10n.dart').readAsStringSync();
      final dictMatch = RegExp(r'_arToEnDictionary\s*=\s*\{(.*?)\n  \};', dotAll: true)
          .firstMatch(l10nSrc);
      expect(dictMatch, isNotNull);
      final en = AppLocalizations.byBool(true);
      final trSingleArg = RegExp(r"""\.tr\(\s*'((?:[^'\\$]|\\.)*[\u0600-\u06FF](?:[^'\\$]|\\.)*)'\s*\)""");
      final missing = <String>{};
      for (final entity in Directory('lib').listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        if (entity.path.endsWith('core/l10n.dart')) continue;
        final src = entity.readAsStringSync();
        for (final m in trSingleArg.allMatches(src)) {
          final key = m.group(1)!.replaceAll(r"\'", "'").replaceAll(r'\n', '\n');
          if (en.text(key) == key) {
            missing.add('${entity.path}: $key');
          }
        }
      }
      expect(missing, isEmpty, reason: 'Untranslated single-arg .tr() keys:\n${missing.take(30).join('\n')}');
    });
  });

  group('Overlay Localization Widget Test', () {
    testWidgets('QuickPosOverlayApp switches to LTR and English when Locale(en) is passed', (tester) async {
      await tester.pumpWidget(
        QuickPosOverlayApp(
          link: _FakeQuickPosLink(),
          locale: const Locale('en'),
        ),
      );
      await tester.pumpAndSettle();

      final dir = tester.widget<Directionality>(find.byType(Directionality).first);
      expect(dir.textDirection, TextDirection.ltr);
    });
  });
}
