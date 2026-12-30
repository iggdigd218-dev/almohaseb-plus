import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:nexora_app/core/app_version.dart';
import 'package:nexora_app/data/update_installer.dart';
import 'package:nexora_app/data/update_service.dart';

void main() {
  group('UpdateInstaller.isTrustedUpdateUrl', () {
    test('يقبل النطاقات الرسمية الموثوقة عبر HTTPS فقط', () {
      const trusted = <String>[
        'https://iggdigd218-dev.github.io/almohaseb-plus/Almohaseb-Plus-arm64.apk',
        'https://iggdigd218-dev.github.io/almohaseb-plus/NexoraSetup.exe',
        'https://iggdigd218-dev.github.io/almohaseb-plus/version.json',
        'https://github.com/iggdigd218-dev/almohaseb-plus/releases/download/latest/Almohaseb-Plus-arm64.apk',
        'https://github.com/iggdigd218-dev/almohaseb-plus/releases/latest',
        'https://raw.githubusercontent.com/iggdigd218-dev/almohaseb-plus/releases/NexoraSetup.exe',
        'https://objects.githubusercontent.com/github-production-release-asset-2e65be/123',
        'https://release-assets.githubusercontent.com/assets/app.apk',
        'https://github-releases.githubusercontent.com/assets/app.apk',
        'https://nexora-broker.web.app/updates/app.apk',
        'https://nexora-broker-default-rtdb.europe-west1.firebasedatabase.app/system/plus/version_manifest.json',
      ];
      for (final url in trusted) {
        expect(UpdateInstaller.isTrustedUpdateUrl(url), isTrue, reason: url);
      }
    });

    test('يرفض النطاقات المقلّدة والمسارات المخالفة والمخططات الضارة وبيانات الاعتماد', () {
      const untrusted = <String>[
        '',
        'http://iggdigd218-dev.github.io/almohaseb-plus/Almohaseb-Plus-arm64.apk',
        'javascript:alert(1)',
        'file:///etc/passwd',
        'content://com.android.externalstorage.documents/tree/primary%3ADownload',
        'data:text/html,<script>alert(1)</script>',
        'https://iggdigd218-dev.github.io.evil.com/almohaseb-plus/app.apk',
        'https://evil-github.com/iggdigd218-dev/almohaseb-plus/releases/download/latest/app.apk',
        'https://github.com.evil.com/iggdigd218-dev/almohaseb-plus/releases/download/latest/app.apk',
        'https://github.com/attacker/evil/releases/download/latest/app.apk',
        'https://raw.githubusercontent.com/attacker/evil/main/app.apk',
        'https://iggdigd218-dev.github.io/other-repo/app.apk',
        'https://github.com@evil.com/iggdigd218-dev/almohaseb-plus/app.apk',
        'https://user:pass@iggdigd218-dev.github.io/almohaseb-plus/app.apk',
        'https://iggdigd218-dev.github.io:8443/almohaseb-plus/app.apk',
        'https://iggdigd218-dev.github.io./almohaseb-plus/app.apk',
        'https://iggdigd218-dev.github.io/almohaseb-plus/../../other/app.apk',
        'https://iggdigd218-dev.github.io/almohaseb-plus/%2e%2e/other/app.apk',
        'https://iggdigd218-dev.github.io/almohaseb-plus\\evil.apk',
        'https://iggdigd218-dev.github.io/almohaseb-plus/app.apk\r\nX-Injected: 1',
      ];
      for (final url in untrusted) {
        expect(UpdateInstaller.isTrustedUpdateUrl(url), isFalse, reason: url);
      }
    });
  });

  group('UpdateService & UpdateInstaller security enforcement', () {
    test('يرفض روابط تنزيل ضارة في بيان أندرويد وويندوز ويعود إلى رابط آمن فقط', () async {
      final body = jsonEncode({
        'version': '9.9.9+999',
        'releaseUrl': 'https://evil.example/release',
        'downloads': {
          'android': 'https://github.com/attacker/evil/releases/download/latest/a.apk',
          'windows': 'http://evil.example/NexoraSetup.exe',
        },
      });
      final androidSvc = UpdateService(
        manifestUrl: 'https://example.com/version.json',
        current: const AppSemVer(3, 0, 0, 1),
        platform: UpdatePlatform.android,
        clientFactory: () => MockClient(
          (_) async => http.Response(body, 200),
        ),
      );
      final androidInfo = await androidSvc.check();
      expect(androidInfo.downloadUrl, isNull);
      expect(androidInfo.releaseUrl, UpdateService.kFallbackReleaseUrl);

      final winSvc = UpdateService(
        manifestUrl: 'https://example.com/version.json',
        current: const AppSemVer(3, 0, 0, 1),
        platform: UpdatePlatform.windows,
        clientFactory: () => MockClient(
          (_) async => http.Response(body, 200),
        ),
      );
      final winInfo = await winSvc.check();
      expect(UpdateInstaller.isTrustedUpdateUrl(winInfo.downloadUrl), isTrue);
      expect(winInfo.downloadUrl, isNot(contains('evil.example')));
    });

    test('downloadAndInstall يرفض الرابط غير الموثوق فوراً', () async {
      final installer = UpdateInstaller();
      final events = await installer
          .downloadAndInstall('https://evil.example/fake.apk')
          .toList();
      expect(events, isNotEmpty);
      expect(events.first.phase, InstallPhase.failed);
    });

    test('يرفض إعادة توجيه بيان التحديث إلى نطاق غير موثوق', () async {
      final svc = UpdateService(
        manifestUrl: UpdateService.kDefaultManifestUrl,
        current: const AppSemVer(3, 0, 0, 1),
        platform: UpdatePlatform.android,
        clientFactory: () => MockClient(
          (_) async => http.Response(
            '',
            302,
            headers: {'location': 'https://evil.example/version.json'},
          ),
        ),
      );
      final info = await svc.check();
      expect(info.status, UpdateStatus.unknown);
      expect(info.hasUpdate, isFalse);
    });

    test('pickAndroidApkUrl يرفض بيانات الاعتماد والمنافذ المخصصة والمخططات الخطرة', () {
      expect(
        pickAndroidApkUrl({'android': 'https://user@ex.test/app.apk'}, 'arm64'),
        isNull,
      );
      expect(
        pickAndroidApkUrl({'android': 'https://ex.test:8443/app.apk'}, 'arm64'),
        isNull,
      );
      expect(
        pickAndroidApkUrl({'android': 'javascript:alert(1)'}, 'arm64'),
        isNull,
      );
    });
  });
}
