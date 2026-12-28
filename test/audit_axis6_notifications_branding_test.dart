import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexora_app/data/backup_engine.dart';
import 'package:nexora_app/data/sync/subscription_guard.dart';

void main() {
  group('Axis 6 — BackupManifest Dual-Brand Compatibility', () {
    test('accepts legacy nexora manifest app id', () {
      final manifest = BackupManifest.fromJson({
        'app': 'nexora',
        'version': '3.99.2',
        'workspace_id': 'ws_1',
        'created_at': '2026-12-19T12:00:00Z',
        'schema_version': 10,
      });
      expect(manifest.app, 'nexora');
      expect(manifest.workspaceId, 'ws_1');
    });

    test('accepts new almohaseb manifest app id (case-insensitive)', () {
      final manifest = BackupManifest.fromJson({
        'app': 'Almohaseb',
        'version': '3.99.2',
        'workspace_id': 'ws_2',
        'created_at': '2026-12-19T12:00:00Z',
        'schema_version': 10,
      });
      expect(manifest.app, 'Almohaseb');
      expect(manifest.workspaceId, 'ws_2');
    });

    test('rejects unknown app id with Almohaseb error copy', () {
      expect(
        () => BackupManifest.fromJson({
          'app': 'other_app',
          'version': '1.0.0',
        }),
        throwsA(
          isA<BackupRestoreException>().having(
            (e) => e.message,
            'message',
            contains('Almohaseb'),
          ),
        ),
      );
    });
  });

  group('Axis 6 — Branding & Watermark Constants', () {
    test('kWatermarkText uses Almohaseb official branding', () {
      expect(kWatermarkText, contains('المحاسب'));
      expect(kWatermarkText, contains('Almohaseb'));
    });

    test('notifications_sheet reads cloudBackendUrl via effectiveBackendUrl', () {
      final src = File('lib/ui/notifications_sheet.dart').readAsStringSync();
      expect(src, contains("effectiveBackendUrl(settings['cloudBackendUrl'])"));
      expect(src, isNot(contains("settings['backend_url']")));
    });

    test('visible branding files use Almohaseb and المحاسب consistently', () {
      expect(
        File('lib/core/l10n.dart').readAsStringSync(),
        contains("'المحاسب': 'Almohaseb'"),
      );
      expect(
        File('lib/main.dart').readAsStringSync(),
        contains("title: isEn ? 'Almohaseb' : 'المحاسب'"),
      );
      expect(
        File('lib/services/floating_pos_service.dart').readAsStringSync(),
        contains('استعلام المحاسب — بيع سريع'),
      );
      expect(
        File('lib/ui/settings_screen.dart').readAsStringSync(),
        contains('تطوير: منير الوصابي 774190040'),
      );
      final rc = File('windows/runner/Runner.rc').readAsStringSync();
      expect(rc, contains('"CompanyName", "Almohaseb"'));
      expect(rc, contains('"ProductName", "Almohaseb"'));
      expect(rc, contains('"OriginalFilename", "nexora_app.exe"'));
    });
  });

  group('Axis 6 — RTDB Security Rules & Protected Identifiers', () {
    test('database.rules.json is valid JSON with admin-only system/packages', () {
      final raw = File('firebase/database.rules.json').readAsStringSync();
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final rules = decoded['rules'] as Map<String, dynamic>;
      final system = rules['system'] as Map<String, dynamic>;
      expect(system.containsKey('broadcast_alerts'), isTrue);
      final packages = system['packages'] as Map<String, dynamic>;
      final readRule = '${packages['.read']}';
      final writeRule = '${packages['.write']}';
      expect(readRule, contains('auth.token.admin === true'));
      expect(writeRule, contains('auth.token.admin === true'));
      expect(readRule, isNot(equals('true')));
      expect(readRule, isNot(equals('auth != null')));
      // Protected Category B protocol rule remains intact
      expect(raw, contains('NEXORA_AI_CORE_RPC'));
    });

    test('cloud_control_service enforces 14-day workspace alert retention and checks support replies', () {
      final src =
          File('lib/data/sync/cloud_control_service.dart').readAsStringSync();
      expect(src, contains('kWorkspaceAlertRetentionMs'));
      expect(src, contains('_checkSupportChatReplies'));
      expect(src, contains('_checkBackupFreshness'));
      expect(src, contains("entityType: 'support_chat'"));
    });
  });
}
