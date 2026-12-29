// 🌐 خدمة مركز التحكم السحابي والتنبيهات وإدارة الأجهزة (Cloud Control Service).
//
// تدير:
//  1) حفظ وقراءة رمز FCM والتنبيهات المباشرة (In-App & Broadcast Alerts).
//  2) الإدارة عن بعد: زر التعليق الفوري (Kill Switch)، التحديث الإجباري، وضع الصيانة.
//  3) تتبع نشاط الأجهزة (Connected Devices) وتلقي أمر النسخ الفوري.
//  4) شحن وتفعيل التراخيص ذاتياً عبر أكواد القسائم (Voucher Keys).
//  5) الدعم الفني المباشر مع الإدارة (Text & Emojis Only).
import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/app_version.dart';
import '../../core/cloud_config.dart';
import '../../core/device_names.dart';
import '../../core/diagnostic_logger.dart';
import '../../core/license_model.dart';
import '../../core/sfx.dart';
import '../repository.dart';
import 'cloud_join.dart';
import 'device_id.dart';
import 'firebase_auth_service.dart';
import 'subscription_guard.dart';

class CloudControlService {
  CloudControlService._();
  static final CloudControlService instance = CloudControlService._();

  final ValueNotifier<bool> isFrozenNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<bool> forceUpdateNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<bool> maintenanceActiveNotifier =
      ValueNotifier<bool>(false);
  final ValueNotifier<String> maintenanceMessageNotifier =
      ValueNotifier<String>('');
  final ValueNotifier<List<CloudAlert>> cloudAlertsNotifier =
      ValueNotifier<List<CloudAlert>>([]);
  final ValueNotifier<int> unreadAlertCountNotifier = ValueNotifier<int>(0);
  // (PR-6) اسم جهازنا الحي: يُحدَّث عند استقبال إعادة تسمية من المدير عبر
  // المستمع اللحظي — تستمع له الواجهة لتحدّث الاسم دون إعادة تشغيل.
  final ValueNotifier<String> deviceNameNotifier = ValueNotifier<String>('');

  static const String _kReadAlertIdsPref = 'read_cloud_alert_ids';
  Set<String>? _cachedReadAlertIds;

  Future<Set<String>> _loadReadAlertIds() async {
    if (_cachedReadAlertIds != null) return _cachedReadAlertIds!;
    try {
      final sp = await SharedPreferences.getInstance();
      final list = sp.getStringList(_kReadAlertIdsPref) ?? const [];
      _cachedReadAlertIds = list.toSet();
    } catch (_) {
      _cachedReadAlertIds ??= <String>{};
    }
    return _cachedReadAlertIds!;
  }

  /// معالج عند وصول تنبيه سحابي جديد في الوقت الفعلي
  void Function(CloudAlert alert)? onNewAlertReceived;

  final Set<String> _notifiedAlertIds = <String>{};

  Timer? _heartbeatTimer;
  bool _isChecking = false;
  DateTime _lastIdentityScanAt = DateTime.fromMillisecondsSinceEpoch(0);
  String _lastIdentityScanKey = '';
  bool _lastIdentityRegistered = false;
  static const Duration _identityScanInterval = Duration(minutes: 5);
  static const Duration _identityRetryInterval = Duration(seconds: 60);

  /// بدء المراقبة الدورية لمركز التحكم (نبض كل 30 ثانية).
  void startPeriodicHeartbeat(Repo repo) {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      checkControlCenter(repo);
    });
    // فحص أولي فوري
    checkControlCenter(repo);
  }

  void stop() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _isChecking = false;
    _lastIdentityScanKey = '';
  }

  /// (PR-6) مزامنة اسم جهازنا من السحابة (المستمع اللحظي للعضو): يستمع لعقدة
  /// السجل (roster — تكتبها إعادة تسمية المدير عبر بثّ السجل) وعقدة الجهاز
  /// (devices — التعديل المباشر من تطبيق الإدارة)؛ الاسم الأحدث يُطبَّق محلياً
  /// عبر renameSelfDevice (جدول devices + الإعدادات + users) ويُبَثّ للواجهة.
  /// حمايتا سباق: اسم بعيد أقدم من صفنا المحلي (updated_at) يُتجاهل، وسجلٌّ
  /// متعارض مع إعادة تسمية ذاتية لحظة الدفع يُقفل الفرع الثاني — آخر كاتب يفوز.
  Future<void> _syncSelfNameFromCloud(Repo repo, String base, String encWs,
      String encDev, String devId, String localName) async {
    try {
      final db = await repo.database;
      var localUpd = '';
      var localRowName = '';
      var recentRenameMs = 0;
      try {
        final rows = await db.query('devices',
            columns: ['name', 'updated_at'],
            where: 'id = ?',
            whereArgs: [devId],
            limit: 1);
        if (rows.isNotEmpty) {
          localUpd = '${rows.first['updated_at'] ?? ''}';
          localRowName = '${rows.first['name'] ?? ''}'.trim();
        }
        final metaRows = await db.query('sync_meta',
            columns: ['value'],
            where: 'key = ?',
            whereArgs: ['selfRenameAtMs:$devId'],
            limit: 1);
        if (metaRows.isNotEmpty) {
          recentRenameMs =
              int.tryParse('${metaRows.first['value'] ?? ''}'.trim()) ?? 0;
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_control_service.L124', e, stackTrace: st);
      }

      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final recentlySelfRenamed =
          recentRenameMs > 0 && (nowMs - recentRenameMs) < 60000;
      final localUpdMs = CloudJoin.parseSyncMs(localUpd);
      final effLocalMs = math.max(localUpdMs, recentRenameMs);
      final effectiveLocalName =
          isCustomDeviceName(localName) ? localName : localRowName;

      // 1) السجل (roster): القناة الرسمية — مقارنة زمنية رقمية بالمللي ثانية (آخر كاتب يفوز)،
      //    مع حماية فترة التهدئة بعد إعادة التسمية المحلية الذاتية.
      final rosterRec =
          await _getJson('$base/workspaces/$encWs/roster/$encDev.json');
      var remoteRosterMs = 0;
      var rosterName = '';
      if (rosterRec != null) {
        rosterName =
            '${rosterRec['name'] ?? rosterRec['deviceName'] ?? rosterRec['device_name'] ?? ''}'
                .trim();
        remoteRosterMs = CloudJoin.parseSyncMs(rosterRec['updated_at']);
        if (rosterName.isNotEmpty && rosterName != localName) {
          final tableAlreadyAgrees = rosterName == localRowName;
          final remoteIsNewer = remoteRosterMs > effLocalMs;
          if (!recentlySelfRenamed &&
              (remoteIsNewer ||
                  tableAlreadyAgrees ||
                  !isCustomDeviceName(effectiveLocalName))) {
            await repo.renameSelfDevice(rosterName);
            deviceNameNotifier.value = rosterName;
          } else if (isCustomDeviceName(effectiveLocalName)) {
            unawaited(CloudJoin.pushDeviceNameIndex(
              backendUrl: base,
              workspaceId: Uri.decodeComponent(encWs),
              deviceId: devId,
              name: effectiveLocalName,
              includeSubscription: await repo.isWorkspaceOwner(),
            ));
          }
          return; // سجل متعارض مع تسمية ذاتية أحدث — لا يُسمح لـ devices بالكتابة فوقه.
        }
      }

      if (recentlySelfRenamed) {
        return;
      }

      // 2) عقدة الجهاز (devices): يُطبق فقط إذا كان الطابع الزمني لـ devices
      //    أحدث صراحةً من الطابع المحلي ومن السجل، وإلا يُصلَح الحقل القديم في السحابة.
      if (rosterRec == null ||
          rosterName == localName ||
          rosterName.isEmpty) {
        final devRec =
            await _getJson('$base/workspaces/$encWs/devices/$encDev.json');
        if (devRec != null) {
          final dn =
              '${devRec['name'] ?? devRec['device_name'] ?? devRec['deviceName'] ?? ''}'
                  .trim();
          final remoteDevMs = CloudJoin.parseSyncMs(devRec['updated_at']);
          if (dn.isNotEmpty && dn != localName && dn != localRowName) {
            final devIsStrictlyNewer = remoteDevMs > effLocalMs &&
                remoteDevMs > remoteRosterMs &&
                effLocalMs > 0;
            final localIsPlaceholder = !isCustomDeviceName(effectiveLocalName);
            if (devIsStrictlyNewer ||
                (localIsPlaceholder && remoteDevMs >= effLocalMs)) {
              await repo.renameSelfDevice(dn);
              deviceNameNotifier.value = dn;
            } else if (isCustomDeviceName(effectiveLocalName)) {
              unawaited(CloudJoin.pushDeviceNameIndex(
                backendUrl: base,
                workspaceId: Uri.decodeComponent(encWs),
                deviceId: devId,
                name: effectiveLocalName,
                includeSubscription: await repo.isWorkspaceOwner(),
              ));
            }
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_control_service.L204', e, stackTrace: st);
    }
  }

  /// فحص شامل لمركز التحكم السحابي وتحديث حالة الأجهزة والتنبيهات.
  Future<void> checkControlCenter(Repo repo) async {
    if (_isChecking) return;
    _isChecking = true;
    try {
      final st = await repo.settings();
      final backendUrl =
          effectiveBackendUrl((st['cloudBackendUrl'] ?? '').toString());
      if (backendUrl.isEmpty) return;

      final wsId = await SubscriptionGuard.workspaceIdFor(repo);
      if (wsId.isEmpty || wsId == 'default') return;

      // منع إنشاء أي عقدة مساحة عمل في السحابة (/workspaces/{workspaceId})
      // إلا بعد استكمال كافة حقول التسجيل الإلزامية للمنشأة أو الحساب الفردي
      // (الاسم التجاري، رقم الهاتف، البريد، النشاط، العملة) أو الانضمام لمساحة قائمة.
      final isReadyForCloud = await SubscriptionGuard.isWorkspaceCloudReady(repo);
      if (!isReadyForCloud) return;

      var devId = await ensureDeviceId(repo);
      final fpHash = await ensureHardwareFingerprintHash(repo);
      final base = backendUrl.replaceAll(RegExp(r'/+$'), '');
      final encWs = Uri.encodeComponent(wsId);
      final isOwnerRole = await repo.isWorkspaceOwner();
      final myUserUid = (st['account.uid'] ?? '').toString().trim();
      final memberEmail =
          (st['account.email'] ?? st['email'] ?? '').toString().trim().toLowerCase();
      final memberPhone = (st['phone'] ?? st['whatsapp'] ?? '')
          .toString()
          .replaceAll(RegExp(r'[^0-9]'), '');

      // مطابقة آمنة لهوية الجهاز داخل المنشأة: تمنع تصادم الأعضاء عبر البريد المشترك
      // أو البصمة وتقصر حذف التكرارات المؤكدة على المالك فقط دون المساس بأي مالك/عضو آخر.
      final identityScanKey = '$wsId|$devId';
      final nowScan = DateTime.now();
      final minScanGap = _lastIdentityRegistered
          ? _identityScanInterval
          : _identityRetryInterval;
      final shouldScanIdentity = _lastIdentityScanKey != identityScanKey ||
          nowScan.difference(_lastIdentityScanAt) >= minScanGap;
      bool alreadyRegisteredInWorkspace =
          _lastIdentityScanKey == identityScanKey && _lastIdentityRegistered;
      if (shouldScanIdentity) {
      try {
        final existingDevices =
            await _getJson('$base/workspaces/$encWs/devices.json');
        final existingRoster =
            await _getJson('$base/workspaces/$encWs/roster.json');
        String? canonicalId;

        void scanNodeMap(Map<dynamic, dynamic> nodeMap, String subPath) {
          for (final entry in nodeMap.entries) {
            final v = entry.value;
            if (v is! Map) continue;
            final candId =
                '${v['deviceId'] ?? v['device_id'] ?? v['id'] ?? entry.key}'
                    .trim();
            if (candId.isEmpty) continue;
            final candIsOwner = v['is_owner'] == 1 ||
                v['is_owner'] == true ||
                '${v['is_owner'] ?? 0}' == '1' ||
                '${v['role'] ?? ''}' == 'owner';
            if (!isOwnerRole && candIsOwner) continue;
            final candUid = '${v['uid'] ?? ''}'.trim();
            final differentAuthUid = myUserUid.isNotEmpty &&
                !myUserUid.startsWith('email:') &&
                candUid.isNotEmpty &&
                !candUid.startsWith('email:') &&
                candUid != myUserUid;
            if (differentAuthUid) continue;
            final candFp =
                '${v['fingerprint'] ?? v['hw_fingerprint'] ?? v['device_fingerprint'] ?? ''}'
                    .trim();
            final candEmail =
                '${v['email'] ?? v['user_email'] ?? ''}'.trim().toLowerCase();
            final candPhone =
                '${v['phone'] ?? v['phone_number'] ?? ''}'
                    .replaceAll(RegExp(r'[^0-9]'), '');

            final candProduct =
                '${v['app_product'] ?? ''}'.trim().toLowerCase();
            final sameProduct = candProduct == 'almohaseb_plus';
            final hasDifferentFp = fpHash.isNotEmpty &&
                candFp.isNotEmpty &&
                candFp.toLowerCase() != fpHash.toLowerCase();
            final sameEmailAndPhone = sameProduct &&
                !hasDifferentFp &&
                memberEmail.isNotEmpty &&
                candEmail == memberEmail &&
                memberPhone.isNotEmpty &&
                candPhone == memberPhone;
            final sameFp = sameProduct &&
                fpHash.isNotEmpty &&
                candFp.isNotEmpty &&
                candFp.toLowerCase() == fpHash.toLowerCase();
            final sameId = candId.toUpperCase() == devId.toUpperCase();

            if (sameId || sameFp || sameEmailAndPhone) {
              alreadyRegisteredInWorkspace = true;
              if (canonicalId == null || sameId) {
                canonicalId = candId;
              } else if (isOwnerRole &&
                  !candIsOwner &&
                  sameProduct &&
                  candId.toUpperCase() != canonicalId!.toUpperCase() &&
                  sameFp &&
                  candId.toUpperCase() != devId.toUpperCase()) {
                _deleteUrl(
                    '$base/workspaces/$encWs/$subPath/${Uri.encodeComponent(candId)}.json');
              }
            }
          }
        }

        if (existingRoster is Map) {
          scanNodeMap(existingRoster, 'roster');
        }
        if (existingDevices is Map) {
          scanNodeMap(existingDevices, 'devices');
        }

        if (canonicalId != null &&
            canonicalId!.isNotEmpty &&
            canonicalId != devId) {
          devId = await adoptCanonicalDeviceId(
            repo,
            canonicalId!,
            fingerprint: fpHash,
          );
        }
        _lastIdentityScanAt = nowScan;
        _lastIdentityScanKey = '$wsId|$devId';
        _lastIdentityRegistered = alreadyRegisteredInWorkspace;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('cloud_control_service.L340', e, stackTrace: st);
      }
      }

      // 1) فحص حالة التجميد والتعليق (Kill Switch) ومفتاح مزامنة الوسائط السحابية
      final subUrl = '$base/workspaces/${Uri.encodeComponent(wsId)}/subscription.json';
      final subMap = await _getJson(subUrl);
      if (subMap != null) {
        final frozen = subMap['is_frozen'] == true ||
            '${subMap['status']}'.trim().toLowerCase() == 'suspended';
        isFrozenNotifier.value = frozen;

        final featFlags = subMap['feature_flags'];
        final featMap = subMap['features'];
        final allowMedia = subMap['allow_cloud_media_sync'] == true ||
            subMap['cloud_media_sync'] == true ||
            (featFlags is Map &&
                (featFlags['allow_cloud_media_sync'] == true ||
                    featFlags['cloud_media_sync'] == true)) ||
            (featMap is Map &&
                (featMap['allow_cloud_media_sync'] == true ||
                    featMap['cloud_media_sync'] == true));
        final prevAllowMedia =
            (await repo.getSetting('allow_cloud_media_sync')) == '1';
        await repo.setSetting('allow_cloud_media_sync', allowMedia ? '1' : '0');
        unawaited(
          repo.backfillCloudMediaIfNeeded(
            forceItems: allowMedia && !prevAllowMedia,
          ),
        );

        // التحقق من فك ارتباط الجهاز (Unlink Device) للمدير فقط
        final isOwner = await repo.isWorkspaceOwner();
        final boundDevId = '${subMap['deviceId'] ?? subMap['device_id'] ?? ''}'.trim();
        if (isOwner && boundDevId.isEmpty && subMap['status'] == 'active') {
          // تم فك ارتباط الجهاز من لوحة المدير بنجاح — إعادة ربط الجهاز الحالي تلقائياً
          await _patchJson(subUrl, {
            'deviceId': devId,
            'device_id': devId,
          });
        }
      }

      // 2) فحص سياسة التحديث الإجباري (Force Update)
      // (2026-10-29) من مسار بلاس المستقل `/system/plus/*` — لا تتبع سياسات إصدار v2.
      var verPolicy = await _getJson('$base/system/plus/version_policy.json');
      verPolicy ??= await _getJson('$base/system/plus/force_update.json');
      if (verPolicy != null) {
        final minBuild = _asInt(verPolicy['min_build'] ??
            verPolicy['min_version'] ??
            verPolicy['minBuild']);
        if (minBuild > 0 && kAppBuild < minBuild) {
          forceUpdateNotifier.value = true;
        } else {
          forceUpdateNotifier.value = false;
        }
      }

      // 3) فحص وضع الصيانة السحابي (Maintenance Mode)
      var maint = await _getJson('$base/system/maintenance.json');
      maint ??= await _getJson('$base/system/maintenance_mode.json');
      if (maint != null &&
          (maint['is_active'] == true || maint['isActive'] == true)) {
        maintenanceActiveNotifier.value = true;
        maintenanceMessageNotifier.value =
            '${maint['message'] ?? 'الخوادم قيد الصيانة المؤقتة لتحديث الخدمات'}';
      } else {
        maintenanceActiveNotifier.value = false;
        maintenanceMessageNotifier.value = '';
      }

      // 4) تسجيل نبض الجهاز والنشاط ورمز الإشعارات وبيانات المنشأة (Heartbeat & Metadata)
      final encDev = Uri.encodeComponent(devId);
      final revokedRec = await _getJson(
              '$base/workspaces/$encWs/revoked_devices/$encDev.json') ??
          await _getJson('$base/workspaces/$encWs/evictions/$encDev.json');
      var isRevokedOrEvicted = revokedRec is Map && revokedRec.isNotEmpty;
      // (PR-5) المقارنة الزمنية في مستمع الطرد: لا يُنفَّذ الطرد إلا إذا كان
      // طابع الشاهد أحدث من طابع آخر انضمام ناجح (sync.joinedAtMs)؛ الشاهد
      // الأقدم أثرٌ منتهٍ يُتجاهل ويُمسح ذاتياً — لا طرد بأثرٍ سابقٍ على انضمام.
      if (revokedRec is Map && revokedRec.isNotEmpty) {
        final joinedMs = int.tryParse(st['sync.joinedAtMs'] ?? '') ?? 0;
        final evictMs = CloudJoin.extractEvictionTimeMs(revokedRec);
        if (joinedMs > 0 && (evictMs == 0 || evictMs <= joinedMs + 5000)) {
          isRevokedOrEvicted = false;
          try {
            await _deleteUrl(
                '$base/workspaces/$encWs/revoked_devices/$encDev.json');
            await _deleteUrl(
                '$base/workspaces/$encWs/evictions/$encDev.json');
          } catch (e) {
            DiagnosticLogger.instance.recordError(
              'cloud_control.stale_eviction_cleanup',
              e,
            );
          }
        }
      }

      final devName = (st['profile.owner_name'] ??
              st['account.name'] ??
              st['sync.deviceName'] ??
              'جهاز')
          .trim();
      final storeName = (st['businessName'] ?? '').trim();
      final clientName = (st['profile.owner_name'] ??
              st['account.name'] ??
              st['sync.deviceName'] ??
              st['managerName'] ??
              '')
          .trim();
      final phone = (st['phone'] ?? st['whatsapp'] ?? '').trim();
      final devUrl = '$base/workspaces/$encWs/devices/$encDev.json';
      final platformName = kIsWeb
          ? 'web'
          : Platform.isAndroid
              ? 'Android'
              : Platform.isWindows
                  ? 'Windows'
                  : Platform.operatingSystem;

      final fcmToken = 'fcm_${devId.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '')}';

      // (PR-6) المستمع اللحظي لاسم جهازنا: مقارنة اسم السجل السحابي (roster
      // — القناة الرسمية لإعادة تسمية المدير) وعقدة الجهاز (devices) بالاسم
      // المحلي؛ أي اختلاف أحدث يُطبَّق فوراً (devices + settings + users)
      // ويُبَثّ للمزوّدات الحية — بلا إعادة تشغيل.
      if (!isRevokedOrEvicted) {
        try {
          await _syncSelfNameFromCloud(
              repo, base, encWs, encDev, devId, devName);
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_control_service.L470', e, stackTrace: st);
        }
      }

      if (!isRevokedOrEvicted) {
        final devPayload = <String, dynamic>{
          'deviceId': devId,
          'device_id': devId,
          'model': platformName,
          'platform': platformName,
          'last_seen': {'.sv': 'timestamp'},
          'lastSeenAt': {'.sv': 'timestamp'},
          'last_seen_at': {'.sv': 'timestamp'},
          'status': 'online',
          'installed_version': '$kAppVersion+$kAppBuild',
          'app_version': '$kAppVersion+$kAppBuild',
          'fcm_token': fcmToken,
          if (fpHash.isNotEmpty) 'fingerprint': fpHash,
          if (fpHash.isNotEmpty) 'hw_fingerprint': fpHash,
        };
        // (PR-6) هوية أول تسجيل فقط: الاسم يُدفع مرة واحدة عند أول ربط —
        // النبض الدوري لا يحمل أي اسم (جهاز/عميل) حتى لا يكتب فوق تعديل
        // المدير بالاسم القديم المخزن في الذاكرة (ارتداد الاسم). التحديثات
        // اللاحقة تتم حصراً عبر الدفع الذري عند إعادة التسمية.
        if (!alreadyRegisteredInWorkspace) {
          devPayload['deviceName'] = devName;
          devPayload['device_name'] = devName;
          devPayload['linkedAt'] = {'.sv': 'timestamp'};
          devPayload['linked_at'] = {'.sv': 'timestamp'};
          if (clientName.isNotEmpty) {
            devPayload['clientName'] = clientName;
            devPayload['client_name'] = clientName;
          }
        }
        if (storeName.isNotEmpty) {
          devPayload['storeName'] = storeName;
          devPayload['store_name'] = storeName;
        }
        if (phone.isNotEmpty) {
          devPayload['phone'] = phone;
        }
        if (memberEmail.isNotEmpty) {
          devPayload['email'] = memberEmail;
        }
        await _patchJson(devUrl, devPayload);
        try {
          final localDb = await repo.database;
          await localDb.update(
            'devices',
            {
              'app_version': '$kAppVersion+$kAppBuild',
              'last_seen_at': DateTime.now().toIso8601String(),
            },
            where: 'id = ?',
            whereArgs: [devId],
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_control_service.L525', e, stackTrace: st);
        }
        try {
          final rosterUrl =
              '$base/workspaces/$encWs/roster/$encDev.json';
          await _patchJson(rosterUrl, {
            'app_version': '$kAppVersion+$kAppBuild',
            'installed_version': '$kAppVersion+$kAppBuild',
            'last_seen': {'.sv': 'timestamp'},
            'lastSeenAt': {'.sv': 'timestamp'},
            'last_seen_at': {'.sv': 'timestamp'},
          });
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_control_service.L536', e, stackTrace: st);
        }
      }

      // حفظ رمز الإشعارات وبيانات المنشأة مع عقدة الاشتراك (للمدير فقط)
      if (await repo.isWorkspaceOwner()) {
        final fcmWsUrl =
            '$base/workspaces/${Uri.encodeComponent(wsId)}/subscription.json';
        final subPatch = <String, dynamic>{
          'fcm_token': fcmToken,
          'last_seen_at': {'.sv': 'timestamp'},
          'lastSeenAt': {'.sv': 'timestamp'},
          'installed_version': '$kAppVersion+$kAppBuild',
          'device_id': devId,
          'deviceId': devId,
          if (memberEmail.isNotEmpty) 'email': memberEmail,
        };
        if (storeName.isNotEmpty) {
          subPatch['store_name'] = storeName;
          subPatch['storeName'] = storeName;
        }
        if (clientName.isNotEmpty) {
          subPatch['client_name'] = clientName;
          subPatch['clientName'] = clientName;
        }
        if (phone.isNotEmpty) {
          subPatch['phone'] = phone;
          subPatch['phone_number'] = phone;
        }
        await _patchJson(fcmWsUrl, subPatch);
      }

      // 5) فحص أمر النسخ الاحتياطي الفوري عن بعد (Remote Instant Backup)
      final ctlUrl =
          '$base/workspaces/${Uri.encodeComponent(wsId)}/control.json';
      final remUrl =
          '$base/workspaces/${Uri.encodeComponent(wsId)}/remote_commands.json';
      final ctlMap = await _getJson(ctlUrl) ?? await _getJson(remUrl);
      if (ctlMap != null &&
          (ctlMap['request_backup'] == true || ctlMap['force_backup'] == true)) {
        // تنفيذ النسخ فوراً
        try {
          final backupRes = await repo.exportForLocalBackup(withImages: false);
          final bSize = jsonEncode(backupRes).length;
          await _patchJson(
              '$base/workspaces/${Uri.encodeComponent(wsId)}/monitoring/backup.json',
              {
                'last_backup_at': {'.sv': 'timestamp'},
                'backup_size_bytes': bSize,
                'status': 'success',
              });
          await _patchJson(ctlUrl, {'request_backup': false, 'force_backup': false});
          await _patchJson(remUrl, {'request_backup': false, 'force_backup': false});
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('cloud_control_service.L588', e, stackTrace: st);
        }
      }

      // 6) جلب التنبيهات السحابية الحية (In-App Cloud Alerts)
      await _fetchCloudAlerts(base, wsId, repo: repo);

      // 7) فحص ردود الدعم الفني غير المقروءة خارج شاشة الدردشة
      await _checkSupportChatReplies(repo, base, wsId);

      // 8) تذكير أسبوعي بلطف عند قدم النسخة الاحتياطية (7 أيام)
      await _checkBackupFreshness(repo);
    } catch (_) {
      // نبض خلفي هادئ
    } finally {
      _isChecking = false;
    }
  }

  static const int kMaxRetentionMs = 6 * 3600 * 1000; // 6 ساعات للبث العام والجدولة
  static const int kWorkspaceAlertRetentionMs =
      14 * 24 * 3600 * 1000; // 14 يوماً لإشعارات المنشأة الإدارية
  static const int kBackupReminderIntervalMs = 7 * 24 * 3600 * 1000; // 7 أيام

  Future<void> _checkSupportChatReplies(
      Repo repo, String base, String wsId) async {
    try {
      final metaUrl =
          '$base/support_chats/${Uri.encodeComponent(wsId)}/meta.json';
      final meta = await _getJson(metaUrl);
      if (meta is! Map) return;
      final unread = meta['unread_by_client'] == true ||
          '${meta['unread_by_client'] ?? ''}'.toLowerCase() == 'true';
      if (!unread) return;
      final updatedAt = _asInt(meta['updated_at'], 0);
      final lastMsg = '${meta['last_message'] ?? ''}'.trim();
      final dedupKey = updatedAt > 0
          ? 'ts_$updatedAt'
          : 'msg_${lastMsg.hashCode}';
      final prevKey =
          ((await repo.getSetting('lastSupportReplyNotifiedKey')) ?? '').trim();
      if (prevKey == dedupKey) return;
      await repo.setSetting('lastSupportReplyNotifiedKey', dedupKey);
      final body = lastMsg.isNotEmpty
          ? lastMsg
          : 'أرسل فريق الدعم الفني رداً جديداً — اضغط لفتح المحادثة.';
      await repo.notify(
        title: 'رد جديد من الدعم الفني',
        body: body,
        kind: 'info',
        entityType: 'support_chat',
        entityId: wsId,
      );
      unawaited(Sfx.systemNotify(
        title: 'رد جديد من الدعم الفني — المحاسب',
        body: body,
        entityType: 'support_chat',
        entityId: wsId,
      ));
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_control_service.L646', e, stackTrace: st);
    }
  }

  Future<void> _checkBackupFreshness(Repo repo) async {
    try {
      final now = DateTime.now().millisecondsSinceEpoch;
      final rawLastBackup =
          ((await repo.getSetting('lastLocalBackupAtMs')) ?? '').trim();
      final lastBackupMs = int.tryParse(rawLastBackup) ?? 0;
      if (lastBackupMs <= 0) {
        // تهيئة صامتة عند أول تشغيل بعد التحديث لتفادي الإزعاج الفوري
        await repo.setSetting('lastLocalBackupAtMs', '$now');
        return;
      }
      if ((now - lastBackupMs) < kBackupReminderIntervalMs) return;
      final rawLastRemind =
          ((await repo.getSetting('lastBackupReminderAtMs')) ?? '').trim();
      final lastRemindMs = int.tryParse(rawLastRemind) ?? 0;
      if (lastRemindMs > 0 && (now - lastRemindMs) < kBackupReminderIntervalMs) {
        return;
      }
      await repo.setSetting('lastBackupReminderAtMs', '$now');
      final daysAgo = ((now - lastBackupMs) / (24 * 3600 * 1000)).floor();
      final body =
          'مضى $daysAgo يوماً على آخر نسخة احتياطية محلية (.nexora). احفظ بياناتك الآن لحمايتها.';
      await repo.notify(
        title: 'تذكير: أنشئ نسخة احتياطية',
        body: body,
        kind: 'warning',
        entityType: 'backup',
      );
      unawaited(Sfx.systemNotify(
        title: 'تذكير النسخ الاحتياطي — المحاسب',
        body: body,
        entityType: 'backup',
      ));
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_control_service.L682', e, stackTrace: st);
    }
  }

  Future<int> _ensureFirstUseMs() async {
    try {
      final sp = await SharedPreferences.getInstance();
      var firstUse = sp.getInt('app_first_use_ms');
      if (firstUse == null) {
        firstUse = DateTime.now().millisecondsSinceEpoch - kMaxRetentionMs;
        await sp.setInt('app_first_use_ms', firstUse);
      }
      return firstUse;
    } catch (_) {
      return DateTime.now().millisecondsSinceEpoch - kMaxRetentionMs;
    }
  }

  /// جلب الإشعارات الخاصة بالمنشأة والإشعارات العامة والإشعارات التلقائية المجدولة
  Future<void> _fetchCloudAlerts(String base, String wsId, {Repo? repo}) async {
    final alerts = <CloudAlert>[];
    final now = DateTime.now().millisecondsSinceEpoch;
    final firstUseMs = await _ensureFirstUseMs();
    final cutoff6h = now - kMaxRetentionMs;
    final cutoff14d = now - kWorkspaceAlertRetentionMs;
    // العتبة الصارمة للبث العام: إما مرور 6 ساعات أو وقت بدء استخدام المستخدم الجديد (أيهما أحدث)
    final effectiveMinTimeMs = firstUseMs > cutoff6h ? firstUseMs : cutoff6h;
    // عتبة إشعارات المنشأة الإدارية: 14 يوماً حتى لا تضيع تنبيهات الإدارة المتأخرة
    final effectiveWsMinTimeMs =
        firstUseMs > cutoff14d ? firstUseMs : cutoff14d;

    // إشعارات المنشأة
    final wsNotifUrl =
        '$base/workspaces/${Uri.encodeComponent(wsId)}/notifications.json';
    final wsNotifs = await _getJson(wsNotifUrl);
    if (wsNotifs is Map) {
      for (final e in wsNotifs.entries) {
        if (e.value is Map) {
          final parsed = CloudAlert.fromJson(e.value as Map, e.key.toString());
          final alert = parsed.targetWs.isNotEmpty
              ? parsed
              : CloudAlert(
                  id: parsed.id,
                  title: parsed.title,
                  body: parsed.body,
                  isModal: parsed.isModal,
                  createdAt: parsed.createdAt,
                  isRead: parsed.isRead,
                  targetWs: wsId,
                );
          if (alert.createdAt >= effectiveWsMinTimeMs) {
            alerts.add(alert);
          }
        }
      }
    }
    // إشعارات البث العام + الإشعارات التلقائية المجدولة حسب الوقت (_scheduled_rules)
    final bcastUrl1 = '$base/system/broadcast_notifications.json';
    final bcastNotifs1 = await _getJson(bcastUrl1);
    if (bcastNotifs1 is Map) {
      for (final e in bcastNotifs1.entries) {
        final keyStr = e.key.toString();
        if (keyStr == '_scheduled_rules' && e.value is Map) {
          final nowDt = DateTime.now();
          final rulesMap = e.value as Map;
          for (final re in rulesMap.entries) {
            if (re.value is! Map) continue;
            final rm = re.value as Map;
            final enabled = rm['enabled'] != false;
            final title = '${rm['title'] ?? ''}'.trim();
            final body = '${rm['body'] ?? ''}'.trim();
            if (!enabled || title.isEmpty || body.isEmpty) continue;
            final hour = _asInt(rm['hour'], 8).clamp(0, 23);
            final minute = _asInt(rm['minute'], 0).clamp(0, 59);
            final schedDt =
                DateTime(nowDt.year, nowDt.month, nowDt.day, hour, minute);
            final schedMs = schedDt.millisecondsSinceEpoch;
            if (now >= schedMs && (now - schedMs) <= kMaxRetentionMs) {
              final ruleId = '${rm['id'] ?? re.key}'.trim();
              final dailyId =
                  'sched_${ruleId}_${nowDt.year}_${nowDt.month}_${nowDt.day}_${hour}_$minute';
              if (!alerts.any((a) => a.id == dailyId)) {
                alerts.add(CloudAlert(
                  id: dailyId,
                  title: title,
                  body: body,
                  isModal: true,
                  createdAt: schedMs,
                ));
              }
            }
          }
          continue;
        }
        if (e.value is Map) {
          final alert = CloudAlert.fromJson(e.value as Map, keyStr);
          if (alert.createdAt >= effectiveMinTimeMs) {
            alerts.add(alert);
          }
        }
      }
    }
    final bcastUrl2 = '$base/system/broadcast_alerts.json';
    final bcastNotifs2 = await _getJson(bcastUrl2);
    if (bcastNotifs2 is Map) {
      for (final e in bcastNotifs2.entries) {
        final id = e.key.toString();
        if (id == '_scheduled_rules') continue;
        if (e.value is Map) {
          if (!alerts.any((a) => a.id == id)) {
            final alert = CloudAlert.fromJson(e.value as Map, id);
            if (alert.createdAt >= effectiveMinTimeMs) {
              alerts.add(alert);
            }
          }
        }
      }
    }

    final readIds = await _loadReadAlertIds();
    final resolvedAlerts = <CloudAlert>[];
    for (final a in alerts) {
      final minForAlert =
          a.targetWs.isNotEmpty ? effectiveWsMinTimeMs : effectiveMinTimeMs;
      if (a.createdAt < minForAlert && !a.id.startsWith('sched_')) {
        continue;
      }
      final isAlreadyRead = a.isRead || readIds.contains(a.id);
      if (isAlreadyRead != a.isRead) {
        resolvedAlerts.add(CloudAlert(
          id: a.id,
          title: a.title,
          body: a.body,
          isModal: a.isModal,
          createdAt: a.createdAt,
          isRead: isAlreadyRead,
          targetWs: a.targetWs,
        ));
      } else {
        resolvedAlerts.add(a);
      }
    }

    resolvedAlerts.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    cloudAlertsNotifier.value = resolvedAlerts;
    final unreadList = resolvedAlerts.where((a) => !a.isRead).toList();
    unreadAlertCountNotifier.value = unreadList.length;

    // سواء عند فتح التطبيق أو أثناء عمله: أي إشعار إداري غير مقروء لم يُعرض بعد ينبثق فوراً
    // مع أرشفة إشعارات المنشأة محلياً في الجرس لضمان بقائها 10 أيام بعد القراءة
    for (final a in unreadList) {
      if (!_notifiedAlertIds.contains(a.id)) {
        _notifiedAlertIds.add(a.id);
        onNewAlertReceived?.call(a);
        if (repo != null && a.targetWs.isNotEmpty) {
          try {
            final archKey = 'archivedWsAlert_${a.id}';
            final already =
                ((await repo.getSetting(archKey)) ?? '').trim() == '1';
            if (!already) {
              await repo.setSetting(archKey, '1');
              await repo.notify(
                title: a.title,
                body: a.body,
                kind: 'info',
                entityType: 'cloud_alert',
                entityId: a.id,
              );
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('cloud_control_service.L850', e, stackTrace: st);
          }
        }
      }
    }
  }

  /// تعليم كافة التنبيهات السحابية كمقروءة وحفظها محلياً في SharedPreferences لمنع عودتها
  Future<void> markAllAlertsRead([String? backendUrl, String? wsId]) async {
    final readIds = await _loadReadAlertIds();
    final currentAlerts = cloudAlertsNotifier.value;
    for (final a in currentAlerts) {
      readIds.add(a.id);
    }
    try {
      final sp = await SharedPreferences.getInstance();
      await sp.setStringList(_kReadAlertIdsPref, readIds.toList());
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_control_service.L866', e, stackTrace: st);
    }

    final updated = currentAlerts.map((a) {
      if (!a.isRead) {
        return CloudAlert(
          id: a.id,
          title: a.title,
          body: a.body,
          isModal: a.isModal,
          createdAt: a.createdAt,
          isRead: true,
          targetWs: a.targetWs,
        );
      }
      return a;
    }).toList();
    cloudAlertsNotifier.value = updated;
    unreadAlertCountNotifier.value = 0;

    if (backendUrl != null &&
        wsId != null &&
        backendUrl.trim().isNotEmpty &&
        wsId.trim().isNotEmpty) {
      for (final a in currentAlerts) {
        if (a.targetWs.isNotEmpty) {
          markAlertAsRead(backendUrl, wsId, a.id);
        }
      }
    }
  }

  /// تعليم إشعار كمقروء وحفظه محلياً في SharedPreferences وسحابياً
  Future<void> markAlertAsRead(
      String backendUrl, String wsId, String notifId) async {
    try {
      final readIds = await _loadReadAlertIds();
      readIds.add(notifId);
      final sp = await SharedPreferences.getInstance();
      await sp.setStringList(_kReadAlertIdsPref, readIds.toList());
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_control_service.L905', e, stackTrace: st);
    }

    final updated = cloudAlertsNotifier.value.map((a) {
      if (a.id == notifId) {
        return CloudAlert(
          id: a.id,
          title: a.title,
          body: a.body,
          isModal: a.isModal,
          createdAt: a.createdAt,
          isRead: true,
          targetWs: a.targetWs,
        );
      }
      return a;
    }).toList();
    cloudAlertsNotifier.value = updated;
    unreadAlertCountNotifier.value = updated.where((a) => !a.isRead).length;

    try {
      final base = backendUrl.replaceAll(RegExp(r'/+$'), '');
      final notifUrl =
          '$base/workspaces/${Uri.encodeComponent(wsId)}/notifications/${Uri.encodeComponent(notifId)}.json';
      await _patchJson(notifUrl, {'isRead': true, 'is_read': true});
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_control_service.L929', e, stackTrace: st);
    }
  }

  /// يحدد بدقة إن كان سجل الاشتراك يمثّل تفعيل مدى الحياة (Lifetime)؛
  /// لمنع استهلاك كود شحن جديد أو تخفيض تاريخ الانتهاء.
  @visibleForTesting
  static bool isSubscriptionLifetimeMap(Map<dynamic, dynamic> sub) {
    final status = '${sub['status'] ?? ''}'.trim().toLowerCase();
    if (status != 'active') return false;
    final planType =
        '${sub['plan_type'] ?? sub['planType'] ?? ''}'.trim().toLowerCase();
    final isLifetimeFlag =
        sub['is_lifetime'] == true || sub['isLifetime'] == true;
    final exp = _asInt(sub['expires_at'] ?? sub['expiryDate']);
    return planType == 'lifetime' ||
        isLifetimeFlag ||
        exp >= DateTime(2090).millisecondsSinceEpoch;
  }

  /// يتحقق قبل استهلاك أي كود شحن من عدم كون المنشأة مفعّلة مدى الحياة.
  @visibleForTesting
  static void assertVoucherAllowedForSubscription(Map<dynamic, dynamic> sub) {
    if (isSubscriptionLifetimeMap(sub)) {
      throw StateError(
        'اشتراك هذه المنشأة مفعّل مدى الحياة بالفعل؛ لا يمكن شحن كود جديد أو تقليص الصلاحية.',
      );
    }
  }

  /// شحن وتفعيل كود الترخيص الذاتي (Voucher Key).
  /// يمدد الاشتراك فورياً ويحدّث حالة الكود في السيرفر إلى "مستخدم".
  Future<VoucherModel> redeemVoucherKey(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
    required String rawVoucherCode,
  }) async {
    final code = rawVoucherCode.trim().toUpperCase();
    if (code.isEmpty) {
      throw ArgumentError('يرجى إدخال كود الشحن');
    }

    final base = backendUrl.replaceAll(RegExp(r'/+$'), '');
    final vchUrl = '$base/vouchers/${Uri.encodeComponent(code)}.json';
    final vchData = await _getJson(vchUrl);
    if (vchData == null) {
      throw StateError('كود الشحن المدخل غير صحيح أو غير موجود بالسيرفر');
    }

    final isUsed = vchData['isUsed'] == true || vchData['is_used'] == true;
    if (isUsed) {
      throw StateError('كود الشحن هذا تم استخدامه مسبقاً وغير صالح للتفعيل');
    }

    final durationDays = _asInt(vchData['durationDays'] ?? vchData['duration_days'], 30);
    final isLifetime =
        vchData['isLifetime'] == true || vchData['is_lifetime'] == true;
    final devId = await ensureDeviceId(repo);
    final nowMs = await SubscriptionGuard.serverNowMs(backendUrl);

    // قراءة الاشتراك الحالي والتحقق الصارم قبل تعليم الكود كمستخدم
    final subUrl =
        '$base/workspaces/${Uri.encodeComponent(workspaceId)}/subscription.json';
    final currentSub = await _getJson(subUrl) ?? {};
    assertVoucherAllowedForSubscription(currentSub);
    final currentExp = _asInt(currentSub['expires_at'] ?? currentSub['expiryDate']);

    int newExpMs;
    if (isLifetime) {
      newExpMs = DateTime(2099, 1, 1).millisecondsSinceEpoch;
    } else {
      final baseExp = (currentExp > nowMs) ? currentExp : nowMs;
      newExpMs = baseExp + (durationDays * 86400000);
    }

    // 1) تعليم الكود كمستخدم في السحابة
    await _patchJson(vchUrl, {
      'isUsed': true,
      'is_used': true,
      'usedByWs': workspaceId,
      'used_by_ws': workspaceId,
      'usedByDevice': devId,
      'used_by_device': devId,
      'usedAt': {'.sv': 'timestamp'},
      'used_at': {'.sv': 'timestamp'},
    });

    // 2) تمديد عقدة الاشتراك السحابية وتفعيل الحساب
    await _patchJson(subUrl, {
      'status': 'active',
      'is_active': true,
      'is_frozen': false,
      'expires_at': newExpMs,
      'expiryDate': newExpMs,
      'last_voucher_used': code,
      'plan_type': isLifetime ? 'lifetime' : (currentSub['plan_type'] ?? 'individual'),
    });

    // 3) تصفير الكاش وإعادة فحص الاشتراك فورياً
    SubscriptionGuard.debugReset();
    await SubscriptionGuard.check(repo,
        backendUrl: backendUrl, workspaceId: workspaceId, force: true);

    return VoucherModel(
      code: code,
      durationDays: durationDays,
      isLifetime: isLifetime,
      createdAt: _asInt(vchData['createdAt']),
      isUsed: true,
      usedByWs: workspaceId,
      usedByDevice: devId,
      usedAt: nowMs,
    );
  }

  /// إرسال رسالة دعم فني جديدة من العميل للإدارة (Text & Emojis Only).
  Future<void> sendSupportMessage(
    Repo repo, {
    required String backendUrl,
    required String workspaceId,
    required String text,
  }) async {
    final cleanText = text.trim();
    if (cleanText.isEmpty) return;

    final base = backendUrl.replaceAll(RegExp(r'/+$'), '');
    final st = await repo.settings();
    final clientName = (st['managerName'] ??
            st['account.name'] ??
            st['sync.deviceName'] ??
            'مسؤول المنشأة')
        .toString()
        .trim();
    final storeName = (st['businessName'] ?? 'منشأة').toString().trim();
    final phone = (st['phone'] ?? st['whatsapp'] ?? '').toString().trim();
    final now = DateTime.now().millisecondsSinceEpoch;
    final msgId = 'msg_${now}_${(cleanText.hashCode.abs() % 10000)}';

    final msgUrl =
        '$base/support_chats/${Uri.encodeComponent(workspaceId)}/messages/${Uri.encodeComponent(msgId)}.json';
    final metaUrl =
        '$base/support_chats/${Uri.encodeComponent(workspaceId)}/meta.json';
    final rootChatUrl =
        '$base/support_chats/${Uri.encodeComponent(workspaceId)}.json';

    final msgPayload = {
      'id': msgId,
      'workspaceId': workspaceId,
      'workspace_id': workspaceId,
      'storeName': storeName,
      'store_name': storeName,
      'clientName': clientName,
      'client_name': clientName,
      'phone': phone,
      'sender': 'client',
      'senderName': clientName,
      'sender_name': clientName,
      'text': cleanText,
      'timestamp': {'.sv': 'timestamp'},
      'created_at': now,
      'createdAt': now,
      'isRead': false,
      'is_read': false,
    };

    await _putJson(msgUrl, msgPayload);

    final chatMeta = {
      'workspaceId': workspaceId,
      'workspace_id': workspaceId,
      'storeName': storeName,
      'store_name': storeName,
      'clientName': clientName,
      'client_name': clientName,
      'phone': phone,
      'lastMessage': cleanText,
      'last_message': cleanText,
      'lastSender': 'client',
      'last_sender': 'client',
      'updatedAt': {'.sv': 'timestamp'},
      'updated_at': now,
      'unreadByAdmin': true,
      'unread_by_admin': true,
      'unreadByClient': false,
      'unread_by_client': false,
    };

    await _patchJson(metaUrl, chatMeta);
    await _patchJson(rootChatUrl, chatMeta);
  }

  /// استرجاع رسائل الدعم الفني
  Future<List<SupportMessage>> fetchSupportMessages(
    String backendUrl,
    String workspaceId,
  ) async {
    final base = backendUrl.replaceAll(RegExp(r'/+$'), '');
    final url =
        '$base/support_chats/${Uri.encodeComponent(workspaceId)}/messages.json';
    final data = await _getJson(url);
    if (data is! Map) return [];

    final list = <SupportMessage>[];
    for (final e in data.entries) {
      if (e.value is Map) {
        list.add(SupportMessage.fromJson(e.value as Map, e.key.toString()));
      }
    }
    list.sort((a, b) => a.timestamp.compareTo(b.timestamp));
    return list;
  }

  // --- دوال مساعدة للاتصال عبر REST ---

  static String? _toRegistryUrl(String url) {
    if (url.contains('/workspaces/')) return null;
    for (final seg in const ['/vouchers/', '/support_chats/', '/system/']) {
      final idx = url.indexOf(seg);
      if (idx > 0) {
        return '${url.substring(0, idx)}/workspaces/_registry${url.substring(idx)}';
      }
    }
    return null;
  }

  static Future<String?> _ensureToken() async {
    var t = FirebaseAuthRest.cachedIdToken;
    if (t != null && t.isNotEmpty) return t;
    try {
      t = await FirebaseAuthRest.cloudIdToken();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_control_service.L1159', e, stackTrace: st);
    }
    return t;
  }

  static Uri _withAuth(String url, String? token) {
    final uri = Uri.parse(url);
    if (token == null || token.isEmpty) return uri;
    final q = Map<String, String>.from(uri.queryParameters)..['auth'] = token;
    return uri.replace(queryParameters: q);
  }

  static Future<dynamic> _getJson(String url) async {
    try {
      var token = await _ensureToken();
      var res = await http
          .get(_withAuth(url, token))
          .timeout(const Duration(seconds: 15));
      if (res.statusCode == 401 || res.statusCode == 403) {
        final fresh = await FirebaseAuthRest.forceRefreshToken();
        if (fresh != null && fresh.isNotEmpty) {
          token = fresh;
          res = await http
              .get(_withAuth(url, token))
              .timeout(const Duration(seconds: 15));
        }
      }
      if (res.statusCode == 401 || res.statusCode == 403) {
        final alt = _toRegistryUrl(url);
        if (alt != null) {
          res = await http
              .get(_withAuth(alt, token))
              .timeout(const Duration(seconds: 15));
        }
      }
      if (res.statusCode < 200 || res.statusCode >= 300) return null;
      final t = res.body.trim();
      if (t.isEmpty || t == 'null') return null;
      return jsonDecode(t);
    } catch (_) {
      return null;
    }
  }

  static Future<void> _patchJson(String url, Map<String, dynamic> body) async {
    try {
      var token = await _ensureToken();
      var res = await http
          .patch(_withAuth(url, token),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode(body))
          .timeout(const Duration(seconds: 15));
      if (res.statusCode == 401 || res.statusCode == 403) {
        final fresh = await FirebaseAuthRest.forceRefreshToken();
        if (fresh != null && fresh.isNotEmpty) {
          token = fresh;
          res = await http
              .patch(_withAuth(url, token),
                  headers: {'Content-Type': 'application/json'},
                  body: jsonEncode(body))
              .timeout(const Duration(seconds: 15));
        }
      }
      if (res.statusCode == 401 || res.statusCode == 403) {
        final alt = _toRegistryUrl(url);
        if (alt != null) {
          await http
              .patch(_withAuth(alt, token),
                  headers: {'Content-Type': 'application/json'},
                  body: jsonEncode(body))
              .timeout(const Duration(seconds: 15));
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_control_service.L1231', e, stackTrace: st);
    }
  }

  static Future<void> _deleteUrl(String url) async {
    try {
      var token = await _ensureToken();
      var res = await http
          .delete(_withAuth(url, token))
          .timeout(const Duration(seconds: 15));
      if (res.statusCode == 401 || res.statusCode == 403) {
        final fresh = await FirebaseAuthRest.forceRefreshToken();
        if (fresh != null && fresh.isNotEmpty) {
          token = fresh;
          res = await http
              .delete(_withAuth(url, token))
              .timeout(const Duration(seconds: 15));
        }
      }
      if (res.statusCode == 401 || res.statusCode == 403) {
        final alt = _toRegistryUrl(url);
        if (alt != null) {
          await http
              .delete(_withAuth(alt, token))
              .timeout(const Duration(seconds: 15));
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_control_service.L1257', e, stackTrace: st);
    }
  }

  static Future<void> _putJson(String url, Object body) async {
    try {
      var token = await _ensureToken();
      var res = await http
          .put(_withAuth(url, token),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode(body))
          .timeout(const Duration(seconds: 15));
      if (res.statusCode == 401 || res.statusCode == 403) {
        final fresh = await FirebaseAuthRest.forceRefreshToken();
        if (fresh != null && fresh.isNotEmpty) {
          token = fresh;
          res = await http
              .put(_withAuth(url, token),
                  headers: {'Content-Type': 'application/json'},
                  body: jsonEncode(body))
              .timeout(const Duration(seconds: 15));
        }
      }
      if (res.statusCode == 401 || res.statusCode == 403) {
        final alt = _toRegistryUrl(url);
        if (alt != null) {
          await http
              .put(_withAuth(alt, token),
                  headers: {'Content-Type': 'application/json'},
                  body: jsonEncode(body))
              .timeout(const Duration(seconds: 15));
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('cloud_control_service.L1289', e, stackTrace: st);
    }
  }

  static int _asInt(Object? v, [int dflt = 0]) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v.trim()) ?? dflt;
    return dflt;
  }
}
