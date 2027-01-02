import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../core/accounting.dart';
import '../core/accounting_settings.dart';
import '../core/app_version.dart';
import '../core/activity_templates.dart';
import '../core/category_tree.dart' as category_tree;
import '../core/ids.dart';
import '../core/database.dart';
import '../core/device_names.dart';
import '../core/diagnostic_logger.dart';
import '../core/currency_math.dart';
import '../core/format.dart';
import '../core/item_conflict.dart';
import '../core/secret_store.dart';
import '../core/security.dart';
import '../core/media_paths.dart';
import '../core/models.dart';
import '../core/rbac.dart';
import '../core/restaurant_ops.dart';
import '../core/sales_return_math.dart';
import '../core/self_edit_policy.dart';
import '../core/workspace_mode.dart';
import 'sync/account_workspace.dart';
import 'sync/cloud_join.dart';
import 'sync/device_id.dart';
import 'sync/device_registry.dart';
import 'sync/firebase_auth_service.dart';
import 'sync/google_auth_service.dart';
import 'sync/operation.dart';
// (PR-2) استيراد دائري مقصود ومسموح في Dart: امتداد ApplyRemoteOp يوسّع
// Repo من الطرف الآخر، ونحتاج هنا مصالحة المخزون الثابتة فيه.
import 'sync/apply_remote.dart';
import 'sync/inventory_reconcile_guard.dart';
import 'sync/ledger_protocol_sync.dart';
import 'sync/recorder.dart';
import 'sync/snapshot_apply.dart';
import 'sync/unified_snapshot_reader.dart';
import 'sync/stock_ledger_engine.dart';
import 'sync/stock_write_gateway.dart';
import 'sync/subscription_guard.dart';
import 'sync/sync_diagnostics.dart';
import 'sync/sync_op_enricher.dart';
import 'sync/sync_queue.dart';
import 'backup_engine.dart';
import 'daily_harvest_service.dart';
import 'services/cashbox_ledger_service.dart' show CashboxLedgerService;
import 'services/inventory_ledger_service.dart' show InventoryLedgerService;
import 'shift_service.dart';
import 'sync/workspace_service.dart';
import '../core/cloud_config.dart';

part 'repository_erp.dart';

/// خطأ استعادة واضح؛ لا تُعاد رسالة نجاح عند حدوثه.
class BackupImportException implements Exception {
  final String message;

  const BackupImportException(this.message);

  @override
  String toString() => message;
}

/// (سلامة السلة) يُرمى عند محاولة استرجاع سجل من سلة المحذوفات بعد أن
/// حُذف حسابه الأب نهائياً — بدل ترك SQLite يرفض الإدخال باستثناء قيدٍ
/// أجنبي غير معالَج يظهر كانهيار أحمر في الواجهة.
class ParentAccountNotFoundException implements Exception {
  const ParentAccountNotFoundException(this.accountId, this.column);

  /// معرّف الحساب الأب المفقود.
  final int accountId;

  /// العمود الذي كان يُحيل إليه (`account_id` / `from_id` / `to_id`).
  final String column;

  @override
  String toString() =>
      'الحساب الأب ($column = $accountId) محذوف نهائياً — لا يمكن الاسترجاع.';
}

/// يُرمى عند محاولة تسجيل عملية أو فاتورة آجلة على عميل موقوف بيعه الآجل مؤقتاً.
class AccountCreditSuspendedException implements Exception {
  final int accountId;
  final String accountName;
  final String reason;

  const AccountCreditSuspendedException({
    required this.accountId,
    required this.accountName,
    this.reason = '',
  });

  String get message => toString();

  @override
  String toString() => reason.trim().isEmpty
      ? 'البيع الآجل موقوف مؤقتاً للحساب «$accountName» — يرجى السداد أو طلب إعادة التفعيل من مدير المنشأة.'
      : 'البيع الآجل موقوف مؤقتاً للحساب «$accountName» ($reason) — يرجى السداد أو طلب إعادة التفعيل من مدير المنشأة.';
}

/// سطر إدخال صنف في فاتورة مشتريات جملة.
class PurchaseLineInput {
  final int itemId;
  final String name;
  final String unit;
  final double quantity;
  final double buyPrice;
  final double? sellPrice;
  final String? expiryDate;
  final double unitFactor;

  const PurchaseLineInput({
    required this.itemId,
    required this.name,
    this.unit = 'حبة',
    required this.quantity,
    required this.buyPrice,
    this.sellPrice,
    this.expiryDate,
    this.unitFactor = 1.0,
  });

  double get normalizedUnitFactor =>
      (unitFactor.isFinite && unitFactor > 0) ? unitFactor : 1.0;

  double get baseQuantity => quantity * normalizedUnitFactor;

  double get total => quantity * buyPrice;
}

/// ملخص فاتورة مشتريات لعرضها في السجل.
class PurchaseInvoiceSummary {
  final Tx tx;
  final String supplierName;
  final int lineCount;
  final double totalQuantity;
  final String paymentMode; // 'cash' | 'credit' | 'partial'
  final double paidAmount;

  const PurchaseInvoiceSummary({
    required this.tx,
    required this.supplierName,
    required this.lineCount,
    required this.totalQuantity,
    required this.paymentMode,
    required this.paidAmount,
  });
}

/// تنبيه صلاحية منتج محدد بتاريخ صلاحية.
class ExpiryAlert {
  final Item item;
  final DateTime expiryDate;
  final int daysRemaining;

  const ExpiryAlert({
    required this.item,
    required this.expiryDate,
    required this.daysRemaining,
  });

  bool get isExpired => daysRemaining < 0;
}

/// مستودع البيانات — كل قراءة وكتابة تمرّ من هنا.
class Repo {
  /// Optional injection keeps multi-device QA databases independent. Production
  /// callers still use the existing application database by default.
  Repo({Future<Database> Function()? databaseProvider})
      : _databaseProvider = databaseProvider;

  final Future<Database> Function()? _databaseProvider;
  Database? _reopenedOverrideDb;
  bool get hasCustomDatabaseProvider => _databaseProvider != null;
  Future<Database> get _db async {
    if (_reopenedOverrideDb != null) {
      bool isOpen = false;
      try {
        isOpen = _reopenedOverrideDb!.isOpen;
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L184', e, stackTrace: st);
      }
      if (isOpen) return _reopenedOverrideDb!;
    }
    return _databaseProvider != null
        ? _databaseProvider()
        : AppDatabase.instance.database;
  }
  Future<Database> get database async => _db;

  /// استبدال ملف قاعدة البيانات المحلية بملف قاعدة مستخرج من حزمة (.nexora)
  /// وإعادة فتح الاتصال وتحديث هوية المستودع.
  Future<Database> replaceDatabaseFile(
    File sourceDbFile, {
    String? workspaceId,
  }) async {
    _ensureNotVisitMode();
    if (!await canAccessBackupAndRestore()) {
      throw const BackupImportException(
        'عملية استبدال قاعدة البيانات محصورة بمدير المنشأة فقط.',
      );
    }
    if (!await sourceDbFile.exists()) {
      throw const BackupImportException('ملف قاعدة البيانات المستخرج غير موجود.');
    }
    if (_databaseProvider == null) {
      final reopened = await AppDatabase.instance.replaceDatabaseFile(
        sourceDbFile,
        workspaceId: workspaceId,
      );
      if (workspaceId != null && workspaceId.trim().isNotEmpty) {
        _workspaceId = workspaceId.trim();
      }
      await initSyncInfra();
      return reopened;
    }

    final currentDb = await _db;
    final currentPath = currentDb.path;
    Database? probeDb;
    try {
      probeDb = await databaseFactory.openDatabase(
        sourceDbFile.path,
        options: OpenDatabaseOptions(readOnly: true),
      );
      final vRows = await probeDb.rawQuery('PRAGMA user_version');
      final srcVersion = vRows.isNotEmpty
          ? ((vRows.first.values.first as num?)?.toInt() ?? 0)
          : 0;
      if (srcVersion > AppDatabase.schemaVersion) {
        throw BackupImportException(
          'لا يمكن استعادة هذه النسخة لأنها من إصدار أحدث من التطبيق '
          '(مخطط النسخة v$srcVersion مقابل الإصدار الحالي v${AppDatabase.schemaVersion}). '
          'يرجى تحديث التطبيق أولاً ثم إعادة المحاولة.',
        );
      }
    } catch (e) {
      if (e is BackupImportException) rethrow;
    } finally {
      if (probeDb != null && probeDb.isOpen) {
        try {
          await probeDb.close();
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L245', e, stackTrace: st);
        }
      }
    }
    String? preservedDevId = _deviceId;
    String? preservedFp;
    if (currentDb.isOpen) {
      try {
        final stRows = await currentDb.query(
          'settings',
          where: "key IN ('sync.deviceId', 'sync.hwFingerprint')",
        );
        for (final r in stRows) {
          final k = '${r['key'] ?? ''}';
          final v = '${r['value'] ?? ''}';
          if (k == 'sync.deviceId' && v.isNotEmpty) preservedDevId = v;
          if (k == 'sync.hwFingerprint' && v.isNotEmpty) preservedFp = v;
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L262', e, stackTrace: st);
      }
      try {
        await currentDb.close();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L265', e, stackTrace: st);
      }
    }
    _reopenedOverrideDb = null;

    if (currentPath.isEmpty ||
        currentPath == ':memory:' ||
        currentPath.contains('in_memory')) {
      throw const BackupImportException(
        'لا يمكن استبدال ملف قاعدة بيانات في الذاكرة مباشرة.',
      );
    }

    for (final suffix in ['-wal', '-shm', '-journal']) {
      final walFile = File('$currentPath$suffix');
      if (await walFile.exists()) {
        try {
          await walFile.delete();
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L282', e, stackTrace: st);
        }
      }
    }

    await sourceDbFile.copy(currentPath);
    final reopened = await databaseFactory.openDatabase(
      currentPath,
      options: OpenDatabaseOptions(
        version: AppDatabase.schemaVersion,
        onConfigure: (d) => d.execute('PRAGMA foreign_keys = ON'),
        onUpgrade: (d, from, to) =>
            AppDatabase.upgradeSchemaForRestore(d, from, to),
      ),
    );
    await AppDatabase.ensureFullSchema(reopened);
    await AppDatabase.ensureLatestColumns(reopened);
    await AppDatabase.repairOwnerAdminStatus(reopened);
    if (preservedDevId != null && preservedDevId.isNotEmpty) {
      try {
        await reopened.insert('settings', {'key': 'sync.deviceId', 'value': preservedDevId},
            conflictAlgorithm: ConflictAlgorithm.replace);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L303', e, stackTrace: st);
      }
    }
    if (preservedFp != null && preservedFp.isNotEmpty) {
      try {
        await reopened.insert('settings', {'key': 'sync.hwFingerprint', 'value': preservedFp},
            conflictAlgorithm: ConflictAlgorithm.replace);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L309', e, stackTrace: st);
      }
    }
    try {
      final nowMs = DateTime.now().millisecondsSinceEpoch.toString();
      await reopened.insert('settings', {'key': 'sync.lastRestoreAtMs', 'value': nowMs},
          conflictAlgorithm: ConflictAlgorithm.replace);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L315', e, stackTrace: st);
    }
    // [LED-H2] تنظيف طابور المزامنة المعلق ومؤشرات السحب الموروثة من النسخة المستعادة
    try {
      await reopened.delete('sync_queue',
          where: 'status IN (?, ?, ?)',
          whereArgs: ['pending', 'syncing', 'failed']);
      await reopened.delete('sync_meta',
          where:
              "key LIKE 'last_synced_cursor%' OR key LIKE 'lastCloudTs:%' OR key LIKE 'lastRosterPush:%' OR key LIKE 'atomic_sync_barrier%' OR key LIKE 'snapshotThroughTs:%'");
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L324', e, stackTrace: st);
    }
    _reopenedOverrideDb = reopened;
    if (workspaceId != null && workspaceId.trim().isNotEmpty) {
      _workspaceId = workspaceId.trim();
    }
    await initSyncInfra();
    return reopened;
  }

  String? _deviceId;
  String? _workspaceId;
  int? _currentUserId;
  int? _activeOperatorUserId;
  AppUser? _visitUser;
  static const String _kActiveOperatorMetaKey = 'local.activeOperatorUserId';

  /// هل الجلسة حالياً في وضع الزيارة المؤقت (معاينة للقراءة فقط دون إغلاق وردية المشغّل).
  bool get isVisitMode => _visitUser != null;

  /// بيانات المستخدم الزائر الحالي إن كان وضع الزيارة مفعّلاً.
  AppUser? get visitUser => _visitUser;

  /// تفعيل وضع الزيارة المؤقت في الذاكرة فقط دون تعديل جداول المستخدمين أو الورديات.
  void enterVisitMode(AppUser visitor) {
    _visitUser = visitor.copyWith(isMe: true);
  }

  /// إنهاء وضع الزيارة المؤقت والعودة الفورية لهوية المشغّل الفعلي.
  void exitVisitMode() {
    _visitUser = null;
  }

  void _ensureNotVisitMode() {
    if (_visitUser != null) {
      throw StateError(
        'أنت في وضع الزيارة (معاينة للقراءة فقط) — أنهِ وضع الزيارة أو نفّذ تسليم الوردية قبل إجراء أي تعديل.',
      );
    }
  }

  /// تهيئة البنية التحتية للمزامنة (تُستدعى مرة واحدة عند بدء التطبيق).
  Future<void> initSyncInfra() async {
    final db = await _db;
    // إنشاء Workspace افتراضي إن لم يوجد.
    _workspaceId = await ensureWorkspace(db, repo: this);
    await AppDatabase.ensureWorkspaceRow(db, _workspaceId);
    // توليد deviceId ثابت.
    _deviceId = await ensureDeviceId(this);
    // تسجيل هذا الجهاز في جدول devices إن لم يكن مسجلاً.
    final now = DateTime.now().toIso8601String();
    const fullAppVersion = '$kAppVersion+$kAppBuild';
    await db.insert(
        'devices',
        {
          'id': _deviceId,
          'workspace_id': _workspaceId,
          'name': await deviceName(this),
          'platform': Platform.operatingSystem,
          'app_version': fullAppVersion,
          'is_paired': 1,
          'is_owner': 1, // الجهاز المحلي في الوضع المستقل هو المالك.
          // (دفعة 57) السر يُخزَّن معمّى — لا نص صريح على القرص.
          'auth_secret': await SecretStore.protect(generateDeviceSecret()),
          'revoked_at': '',
          'last_seen_at': now,
          'last_sync_at': '',
          'created_at': now,
          'updated_at': now,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore);
    // [Phase 3] إبقاء إصدار الجهاز المحلي محدّثاً في جدول devices كي يعمل
    // حاجز الأمان `allActiveDevicesSupportSingleStockMove` بدقة حقيقية.
    try {
      await db.update(
        'devices',
        {'app_version': fullAppVersion, 'updated_at': now},
        where: "id = ? AND COALESCE(TRIM(app_version), '') <> ?",
        whereArgs: [_deviceId, fullAppVersion],
      );
      await db.update(
        'devices',
        {'platform': Platform.operatingSystem, 'updated_at': now},
        where: "id = ? AND COALESCE(TRIM(platform), '') = ''",
        whereArgs: [_deviceId],
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L409', e, stackTrace: st);
    }

    final st0 = await settings();
    final mode0 = await workspaceMode();
    if (mode0 != 'member') {
      if ((st0['creatorDeviceId'] ?? '').trim().isEmpty && _deviceId != null) {
        await setSetting('creatorDeviceId', _deviceId!);
      }
      if ((st0['account.type'] ?? '') == 'enterprise') {
        await checkAndAutoPromoteManager();
      }
    } else if ((st0['account.email'] ?? st0['email'] ?? '').trim().isNotEmpty) {
      // تعافٍ ذاتي عند الإقلاع: إذا علق جهاز المالك سابقاً في وضع member/agent
      // مع تطابق بريده المسجّل مالكاً للمنشأة، يستعيد صفة المالك فوراً.
      await checkAndAutoPromoteManager();
    }

    // 🛟 بذرة مستخدم مدير افتراضي في أول تشغيل (إذا كان جدول المستخدمين فارغًا).
    final existingUsers = await db.query('users', limit: 1);
    if (existingUsers.isEmpty) {
      final adminPerms = defaultPerms(UserRole.admin);
      final permStr =
          adminPerms.entries.where((e) => e.value).map((e) => e.key).join(',');
      await db.insert('users', {
        'name': 'المدير',
        'role': 'admin',
        'pin': '',
        'password': '',
        'permissions': permStr,
        'device_id': _deviceId ?? '',
        'is_me': 1,
        'active': 1,
        'workspace_id': _workspaceId,
        'deleted_at': '',
        'created_at': now,
        'updated_at': now,
      });
    }

    // المستخدم الحالي (يُستخدم فقط للعمليات التشغيلية؛ أما بريد الحساب وتعيين الجهاز فيرتبطان دائماً بصف صاحب المقعد is_me = 1).
    final me = await currentUser();
    _currentUserId = me?.id;

    // (3.70) املأ بريد حساب السحابة في صف صاحب الحساب الأساسي فقط — دون المساس بأي مشغّل محلي ثانٍ.
    await ensureSelfUserEmail();

    // تأكد من أن جهازنا مرتبط بالمستخدم الرئيسي للمقعد (في الوضع المستقل/المضيف) دون الكتابة بمشغّل مؤقت.
    if (_deviceId != null) {
      int? seatUid = _currentUserId;
      try {
        final seatRows = await db.query(
          'users',
          columns: ['id'],
          where: "is_me = 1 AND COALESCE(deleted_at,'') = ''",
          orderBy: "CASE WHEN role = 'admin' THEN 0 ELSE 1 END, id ASC",
          limit: 1,
        );
        if (seatRows.isNotEmpty) {
          seatUid = (seatRows.first['id'] as num?)?.toInt() ?? seatUid;
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L469', e, stackTrace: st);
      }
      if (seatUid != null) {
        try {
          await db.update(
            'users',
            {'device_id': _deviceId},
            where: "id = ? AND COALESCE(device_id, '') = ''",
            whereArgs: [seatUid],
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L478', e, stackTrace: st);
        }
        final myDev = await db.query(
          'devices',
          where: 'id = ?',
          whereArgs: [_deviceId],
          limit: 1,
        );
        if (myDev.isNotEmpty) {
          final existingUid = myDev.first['user_id'] as int?;
          final existingOwner = (myDev.first['is_owner'] ?? 0) as int;
          if (existingUid != seatUid || (existingOwner == 1 && existingUid == null)) {
            await db.update(
              'devices',
              {'user_id': seatUid, 'paired_by': seatUid},
              where: 'id = ?',
              whereArgs: [_deviceId],
            );
          }
        }
      }
    }

    // استعادة جلسة Google من قاعدة البيانات المحلية فوراً دون انتظار الشبكة
    try {
      final authSvc = GoogleAuthService(db);
      final gu = await authSvc.currentUserFromDb();
      if (gu != null && gu.id.isNotEmpty) {
        final stNow = await settings();
        final preferredName = [
          stNow['profile.owner_name'],
          stNow['account.name'],
          stNow['sync.deviceName'],
          gu.displayName,
        ].map((e) => (e ?? '').trim()).firstWhere(
              (e) => isCustomDeviceName(e),
              orElse: () => (gu.displayName ?? '').trim(),
            );
        await linkWorkspaceToGoogle(
          db,
          workspaceId: _workspaceId!,
          googleId: gu.id,
          email: gu.email,
          name: preferredName,
        );
      }
      unawaited(authSvc.restoreSession());
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L524', e, stackTrace: st);
    }
    try {
      await ensureOrgLogoFileMaterialized();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L527', e, stackTrace: st);
    }
  }

  String? get deviceId => _deviceId;

  /// تحديث معرّف الجهاز المخزن في الذاكرة فوراً عند اعتماده من الإعدادات أو السحابة.
  void updateCachedDeviceId(String newId) {
    final clean = newId.trim();
    if (clean.isNotEmpty) {
      _deviceId = clean;
    }
  }

  bool get hasDeviceId => _deviceId != null && _deviceId!.trim().isNotEmpty;

  String get requireDeviceId {
    if (_deviceId == null) {
      // (دفعة 57) إنهاء التراجع الصامت 'DEVICE-UNKNOWN': معرف زائف كان
      // يتسرب إلى سجل العمليات ويكسر نسب العمليات بين الأجهزة.
      // نطلق إصلاحاً ذاتياً في الخلفية ثم نفشل بصوت عالٍ — أي عملية
      // كتابة قبل اكتمال تهيئة المزامنة يجب أن تُرفض لا أن تُزوَّر.
      unawaited(initSyncInfra().catchError((_) {}));
      throw StateError('هوية الجهاز غير مهيأة بعد — أعد المحاولة خلال لحظات '
          '(initSyncInfra لم يكتمل).');
    }
    return _deviceId!;
  }

  String get requireWorkspaceId => _workspaceId ?? defaultWorkspaceId;

  /// البريد الإلكتروني للمدير (المالك) إن وُجد.
  Future<String> managerEmail() async {
    final st = await settings();
    final em = (st['account.email'] ?? st['email'] ?? '').trim();
    if (em.isNotEmpty) return em;
    try {
      final db = await _db;
      final rows = await db.query('workspaces',
          columns: ['owner_email'],
          where: "owner_email IS NOT NULL AND TRIM(owner_email) != ''",
          limit: 1);
      if (rows.isNotEmpty) {
        return (rows.first['owner_email'] as String?)?.trim() ?? '';
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L569', e, stackTrace: st);
    }
    return '';
  }

  /// (2026-09-30) تطهير أي مساحات عمل محلية بدون بريد إلكتروني عند توفر مساحة بريد معتمدة.
  Future<void> purgeNonEmailWorkspaces() async {
    try {
      final em = await managerEmail();
      if (em.isEmpty) return;
      final activeWs = requireWorkspaceId;
      if (activeWs.isEmpty) return;
      final db = await _db;
      await db.delete(
        'workspaces',
        where: "id != ? AND (owner_email IS NULL OR TRIM(owner_email) = '')",
        whereArgs: [activeWs],
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L586', e, stackTrace: st);
    }
  }

  /// مساحة العمل النشطة المعتمدة في النظام للمنشأة الواحدة حصراً.
  Future<String> activeWorkspaceId() async {
    final db = await _db;
    try {
      final st = await settings();
      final groupId = (st['sync.groupId'] ?? '').trim();
      if (groupId.isNotEmpty) {
        await AppDatabase.ensureWorkspaceRow(db, groupId);
        _workspaceId = groupId;
        return groupId;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L600', e, stackTrace: st);
    }
    try {
      final id = await ensureWorkspace(db, repo: this);
      await AppDatabase.ensureWorkspaceRow(db, id);
      _workspaceId = id;
      return id;
    } catch (_) {
      return _workspaceId ?? 'default';
    }
  }

  /// ══ (2026-09-22 — توجيه العمليات) ══
  /// تثبيت الربط بمساحة المنشأة الواحدة: يضمن وجود صفها الوحيد، ويكتب الإعداد الصريح،
  /// ويحذف أي مساحات عمل أخرى من القاعدة منعاً لتشتت أجهزة المنشأة في مساحات متعددة.
  Future<void> bindWorkspaceId(String workspaceId) async {
    final id = workspaceId.trim();
    if (id.isEmpty) return;
    final dbBefore = await _db;
    await AppDatabase.ensureWorkspaceRow(dbBefore, id);
    // مساحة عمل المنشأة المعتمدة
    await setSetting('sync.workspaceId', id);
    _workspaceId = id;
    if (_databaseProvider == null) {
      try {
        await AppDatabase.instance.openForWorkspace(id);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L625', e, stackTrace: st);
      }
    }
    final dbAfter = await _db;
    await AppDatabase.ensureWorkspaceRow(dbAfter, id);
    await setSetting('sync.workspaceId', id);
    _workspaceId = id;
    await refreshWorkspaceId();
  }

  /// (الاسترداد الذاتي) تحديث كاش معرف المساحة بعد تبديل مستعاد.
  void debugSetWorkspaceId(String ws) => _workspaceId = ws;

  /// (إصلاح حرج 2026-09-19 — المزامنة تموت ثوانٍ بعد الربط) إعادة تحميل
  /// كاش معرف المساحة من جدول workspaces: الانضمام يستبدل الجدول بلقطة
  /// المجموعة لكن الكاش يبقى على معرّف ما قبل الربط، فتُصفَّف العمليات
  /// الجديدة وتُدفع لمساحة خاطئة ويقرأ السحب مساحة خاطئة بينما البيانات
  /// في الصحيحة — بلا أي خطأ ظاهر. عند تغيّر المعرّف تُصوَّب الصفوف المحلية
  /// الضالة (عمليات operations المسجلة بالمعرّف القديم) للمساحة
  /// الصحيحة، فيُنقذ ذلك الأجهزة العالقة حالياً عند أول إقلاع بعد التحديث.
  Future<void> refreshWorkspaceId() async {
    final db = await _db;
    final fresh = await ensureWorkspace(db, repo: this);
    final old = _workspaceId;
    if (old == fresh) return;
    _workspaceId = fresh;
    // تصويب الصفوف المحلية الضالة: جدول operations يحمل معرّف المساحة في
    // كل صف — الصفوف المسجلة بالمعرّف القديم تُصوَّب لتُدفع في المسار
    // الصحيح. (sync_queue لا يحمل معرفاً؛ يشير لعمليات operations فقط.)
    try {
      await db.update(
        'operations',
        {'workspace_id': fresh},
        where: 'workspace_id = ?',
        whereArgs: [old ?? ''],
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L660', e, stackTrace: st);
    }
  }

  // ---------- حالة المساحة (مستقل/مرتبط) ----------

  /// (2026-09-29) قاعدة المدير الحتمية التلقائية:
  /// 1) المدير هو المنشئ: الجهاز الذي أنشأ المنشأة هو المدير بلا تغيير.
  /// 2) الحساب الذي يسجل بالبريد الإلكتروني هو المدير: البريد موجود حصرياً
  ///    في جهاز المدير، وبقية الأعضاء هم فقط أعضاء وتسجيلهم بدون بريد إلكتروني.
  /// يتم التثبيت التلقائي والصامت لصفة المالك (is_owner=1) ووضع المساحة (host)
  /// ورتبة المدير (admin) في الخلفية للمنشأة والمنشئ فقط.
  /// يتحقق مما إذا كانت المساحة المحلية موسومة بالطرد أو الإلغاء القسري.
  Future<bool> isWorkspaceExpelledOrRevoked() async {
    try {
      final db = await _db;
      final rows = await db.query(
        'sync_meta',
        where: "key IN ('selfRevoked', 'workspaceStatus')",
      );
      for (final r in rows) {
        final k = '${r['key'] ?? ''}';
        final v = '${r['value'] ?? ''}'.trim();
        if (k == 'selfRevoked' && v == '1') return true;
        if (k == 'workspaceStatus' && (v == 'expelled' || v == 'revoked')) {
          return true;
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L687', e, stackTrace: st);
    }
    return false;
  }

  /// يتحقق من الطرد النهائي الحقيقي فقط (selfRevoked=1 أو workspaceStatus=expelled)
  /// دون الحظر المؤقت (revoked) الذي يُبقي البيانات ويوقف المزامنة فقط.
  Future<bool> isWorkspacePermanentlyExpelled() async {
    try {
      final db = await _db;
      final rows = await db.query(
        'sync_meta',
        where: "key IN ('selfRevoked', 'workspaceStatus')",
      );
      for (final r in rows) {
        final k = '${r['key'] ?? ''}';
        final v = '${r['value'] ?? ''}'.trim();
        if (k == 'selfRevoked' && v == '1') return true;
        if (k == 'workspaceStatus' && v == 'expelled') return true;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L706', e, stackTrace: st);
    }
    return false;
  }

  Future<bool> checkAndAutoPromoteManager() async {
    try {
      if (await isWorkspaceExpelledOrRevoked()) {
        return false;
      }
      final ownId = _deviceId;
      final st = await settings();
      final isIndiv = isLocalStandaloneAccountType(st['account.type']);
      final now = DateTime.now().toIso8601String();
      final db = await _db;

      if (isIndiv) {
        // الحساب الفردي: المستخدم صاحب الجهاز هو المالك والمدير الحصري لدفتره وبياناته
        if (ownId != null) {
          await db.update(
            'devices',
            {
              'is_owner': 1,
              'is_paired': 1,
              'revoked_at': '',
              'expelled_at': '',
              'updated_at': now,
            },
            where: 'id = ?',
            whereArgs: [ownId],
          );
        }
        await db.insert(
          'sync_meta',
          {'key': 'workspaceMode', 'value': 'standalone'},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        final users = await db.query('users', where: 'is_me = 1', limit: 1);
        final uid = users.isNotEmpty ? (users.first['id'] as int?) : _currentUserId;
        if (uid != null) {
          final permStr = defaultPerms(UserRole.admin)
              .entries
              .where((e) => e.value)
              .map((e) => e.key)
              .join(',');
          await db.update(
            'users',
            {
              'role': 'admin',
              'permissions': permStr,
              'active': 1,
              'is_me': 1,
              'deleted_at': '',
              'updated_at': now,
            },
            where: 'id = ?',
            whereArgs: [uid],
          );
        }
        await ensureSelfPermissionRow(roleCode: 'admin');
        return true;
      }

      final email = (st['account.email'] ?? st['email'] ?? '').trim();
      final creator = (st['creatorDeviceId'] ?? '').trim();
      final uidStr =
          (st['account.uid'] ?? st['account.lastOwnerUid'] ?? '').trim();
      final wsRows = await db.query(
        'workspaces',
        columns: ['owner_email', 'owner_google_id'],
        where: 'id = ?',
        whereArgs: [requireWorkspaceId],
        limit: 1,
      );
      final wsOwnerEmail = wsRows.isNotEmpty
          ? '${wsRows.first['owner_email'] ?? ''}'.trim().toLowerCase()
          : '';
      final wsOwnerUid = wsRows.isNotEmpty
          ? '${wsRows.first['owner_google_id'] ?? ''}'.trim()
          : '';
      final isVerifiedSameOwner = (email.isNotEmpty &&
              email.contains('@') &&
              (wsOwnerEmail.isEmpty || email.toLowerCase() == wsOwnerEmail)) ||
          (uidStr.isNotEmpty && wsOwnerUid.isNotEmpty && uidStr == wsOwnerUid);
      final isExplicitRegisteredOwner =
          (wsOwnerEmail.isNotEmpty &&
                  email.isNotEmpty &&
                  email.contains('@') &&
                  email.toLowerCase() == wsOwnerEmail) ||
              (wsOwnerUid.isNotEmpty && uidStr.isNotEmpty && uidStr == wsOwnerUid);

      // إذا كان الجهاز يحمل حساب المالك الموثق للمنشأة، يُمسح أي قفل تخفيض قديم فوراً.
      final demotedMeta = await db.query(
        'sync_meta',
        where: "key = 'demotedToAgentBy'",
        limit: 1,
      );
      final demotedBy = demotedMeta.isNotEmpty
          ? '${demotedMeta.first['value'] ?? ''}'.trim()
          : '';
      if (demotedBy.isNotEmpty && demotedBy != ownId) {
        if (isVerifiedSameOwner || isExplicitRegisteredOwner) {
          await db.delete('sync_meta', where: "key = 'demotedToAgentBy'");
        } else {
          return false;
        }
      }

      final ownerMetaRows = await db.query(
        'sync_meta',
        where: "key = 'ownerDeviceId'",
        limit: 1,
      );
      final ownerMetaId = ownerMetaRows.isNotEmpty
          ? '${ownerMetaRows.first['value'] ?? ''}'.trim()
          : '';
      final handedOverToOther =
          ownerMetaId.isNotEmpty && ownId != null && ownerMetaId != ownId;

      final isCreator = ownId != null &&
          creator.isNotEmpty &&
          ownId == creator &&
          !handedOverToOther;

      final meta = await db.query('sync_meta', where: "key = 'workspaceMode'", limit: 1);
      final rawMode = meta.isNotEmpty
          ? WorkspaceMode.parse(meta.first['value'] as String?).storageValue
          : '';

      // فحص ما إذا كان الجهاز معزولاً أو مطروداً محلياً
      final revokedMeta = await db.query(
        'sync_meta',
        where: "key = 'selfRevoked'",
        limit: 1,
      );
      final isSelfRevoked = revokedMeta.isNotEmpty &&
          '${revokedMeta.first['value'] ?? ''}'.trim() == '1';
      if (isSelfRevoked) {
        return false;
      }

      // (F9-1: القاعدة السيادية) لا نعتمد على بادئات البريد النصية (cashier@/member@)؛
      // العضو المنضم (rawMode == 'member') لا يترقى ذاتياً أبداً — باستثناء التعافي
      // الصريح لمالك المنشأة المسجل بـ owner_email / owner_google_id في جدول workspaces.
      if (rawMode == 'member' && !isExplicitRegisteredOwner) {
        return false;
      }

      final hasAuthenticatedOwnerEmail = email.isNotEmpty &&
          email.contains('@') &&
          (rawMode != 'member' || isExplicitRegisteredOwner);

      if (!isCreator &&
          !hasAuthenticatedOwnerEmail &&
          rawMode != 'host' &&
          (st['account.type'] ?? '') != 'enterprise') {
        return false;
      }

      if (ownId != null) {
        // ملاحظة معمارية: يُمنع تحويل أي جهاز أو مستخدم آخر إلى دور «وكيل» تلقائياً؛
        // نكتفي بضبط صف جهازنا المحلي is_owner = 1 والإبقاء على بقية الصفوف المحلية
        // بـ is_owner = 0 (مع حفظ الأجهزة الشريكة للمالك في coOwnerDeviceIds).
        await db.update(
          'devices',
          {
            'is_owner': 1,
            'is_paired': 1,
            'revoked_at': '',
            'expelled_at': '',
            'updated_at': now,
          },
          where: 'id = ?',
          whereArgs: [ownId],
        );
        // (2026-09-30) حماية سيادية: صف واحد محلي is_owner = 1 للجهاز النشط فقط.
        await db.update(
          'devices',
          {'is_owner': 0, 'updated_at': now},
          where: 'id != ?',
          whereArgs: [ownId],
        );
      }

      await db.insert(
        'sync_meta',
        {'key': 'workspaceMode', 'value': 'host'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      if (ownId != null) {
        await db.insert(
          'sync_meta',
          {'key': 'ownerDeviceId', 'value': ownId},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }

      final users = await db.query('users', where: 'is_me = 1', limit: 1);
      final uid = users.isNotEmpty ? (users.first['id'] as int?) : _currentUserId;
      if (uid != null) {
        final permStr = defaultPerms(UserRole.admin)
            .entries
            .where((e) => e.value)
            .map((e) => e.key)
            .join(',');
        await db.update(
          'users',
          {
            'role': 'admin',
            'permissions': permStr,
            'active': 1,
            'is_me': 1,
            'deleted_at': '',
            'updated_at': now,
          },
          where: 'id = ?',
          whereArgs: [uid],
        );
      }

      if ((creator.isEmpty || hasAuthenticatedOwnerEmail) && ownId != null) {
        await setSetting('creatorDeviceId', ownId);
      }

      await ensureSelfPermissionRow(roleCode: 'admin');
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<String> workspaceMode() async {
    final db = await _db;
    final r = await db.query(
      'sync_meta',
      where: 'key = ?',
      whereArgs: ['workspaceMode'],
      limit: 1,
    );

    // تطبيع القيم القديمة: 'managed' كانت تُستخدم قديماً بمعنى 'host'.
    final mode = r.isEmpty
        ? 'standalone'
        : WorkspaceMode.parse(r.first['value'] as String?).storageValue;

    if (mode == 'member') {
      return 'member';
    }

    // ══ التئام ذاتي لدور المدير في وضع المؤسسة فقط (مع حظر الأجهزة المطرودة) ══
    if (mode == 'standalone') {
      try {
        if (await isWorkspaceExpelledOrRevoked()) {
          return 'standalone';
        }
        final st = await settings();
        final isEnterprise = (st['account.type'] ?? '') == 'enterprise';
        if (isEnterprise && _deviceId != null) {
          final dev = await db.query('devices',
              where: 'id = ?', whereArgs: [_deviceId], limit: 1);
          final ownerFlag =
              dev.isEmpty || ((dev.first['is_owner'] ?? 0) as int) == 1;
          if (ownerFlag) {
            await db.insert(
              'sync_meta',
              {'key': 'workspaceMode', 'value': 'host'},
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
            return 'host';
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L976', e, stackTrace: st);
      }
    }

    return mode;
  }

  /// وضع المساحة كـ enum مُطبَّع — الاستخدام المفضّل في الكود الجديد.
  Future<WorkspaceMode> workspaceModeEnum() async =>
      WorkspaceMode.parse(await workspaceMode());

  Future<bool> isWorkspaceOwner() async {
    try {
      if (await isWorkspaceExpelledOrRevoked()) {
        return false;
      }
      final st = await settings();
      final isIndiv = isLocalStandaloneAccountType(st['account.type']);
      if (isIndiv) return true;

      final mode = await workspaceMode();
      if (mode == 'member') {
        // (F9-1) عضو المجموعة لا يُعتبر مالكاً للمنشأة ولا يرقّي نفسه تلقائياً عبر البريد
        return false;
      }

      if (_deviceId == null) return true; // قبل التهيئة اعتبره مستقلاً.
      final db = await _db;
      final r = await db.query(
        'devices',
        where: 'id = ?',
        whereArgs: [_deviceId],
        limit: 1,
      );
      if (r.isNotEmpty) return ((r.first['is_owner'] ?? 0) as int) == 1;

      if (mode == 'standalone') return true;
      // صف الجهاز غائب: العلم الاحتياطي يحسم قبل افتراض الاستقلال.
      final meta = await db.query('sync_meta',
          where: 'key = ?', whereArgs: ['ownerDeviceId'], limit: 1);
      if (meta.isNotEmpty) return '${meta.first['value']}' == _deviceId;
      return true;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'repository.isWorkspaceOwner',
        e,
        stackTrace: st,
      );
      return false;
    }
  }

  /// هل يحق لهذا الجهاز إدارة المجموعة وأعضائها؟
  /// متاح لمالك المنشأة (المدير العام) فقط — الوكيل محظور من إدارة الأجهزة والدعوات.
  Future<bool> canManageGroup() async => await isWorkspaceOwner();

  /// قائمة معرفات أجهزة المالك الشريكة المعتمدة لنفس حساب المدير (من `coOwnerDeviceIds`).
  Future<Set<String>> coOwnerDeviceIds() async {
    try {
      final db = await _db;
      final rows = await db.query(
        'sync_meta',
        columns: ['value'],
        where: "key = 'coOwnerDeviceIds'",
        limit: 1,
      );
      if (rows.isEmpty) return const <String>{};
      final raw = '${rows.first['value'] ?? ''}'.trim();
      if (raw.isEmpty) return const <String>{};
      return raw
          .split(',')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toSet();
    } catch (_) {
      return const <String>{};
    }
  }

  /// الجهاز الذي نحن عليه الآن (سجلنا في جدول devices).
  Future<Map<String, Object?>?> ownDeviceRow() async {
    final db = await _db;
    var devId = _deviceId;
    if (devId == null || devId.trim().isEmpty) {
      final st = await settings();
      devId = (st['sync.deviceId'] ?? '').trim();
      if (devId.isNotEmpty) {
        _deviceId = devId;
      }
    }
    if (devId.trim().isEmpty) return null;
    var r = await db.query(
      'devices',
      where: 'id = ?',
      whereArgs: [devId],
      limit: 1,
    );
    if (r.isEmpty) {
      // فحص احتياطي في حال تم اعتماد معرّف بديل في settings أو تبني هوية مسجلة
      final st = await settings();
      final freshId = (st['sync.deviceId'] ?? '').trim();
      if (freshId.isNotEmpty && freshId != devId) {
        _deviceId = freshId;
        r = await db.query(
          'devices',
          where: 'id = ?',
          whereArgs: [freshId],
          limit: 1,
        );
      }
    }
    return r.isEmpty ? null : r.first;
  }

  /// دور المستخدم الموكّل لهذا الجهاز، أو null إذا لم يُعيَّن بعد (عضو جديد بلا صلاحيات).
  /// (الملاحظة 2) توحيد أسماء الأعضاء في جميع الشاشات عبر جدول الروستر (devices) لمنع تضارب الأسماء.
  Future<AppUser?> deviceAssignedUser() async {
    final row = await ownDeviceRow();
    if (row != null) {
      final rawRosterName = '${row['name'] ?? ''}'.trim();
      // (توحيد الثوابت) القائمة مشتركة في core/device_names.dart
      final validRosterName =
          isCustomDeviceName(rawRosterName) ? rawRosterName : '';
      final uid = row['user_id'] as int?;
      if (uid != null) {
        final u = await userById(uid);
        if (u != null) {
          if (validRosterName.isNotEmpty && u.name.trim() != validRosterName) {
            return u.copyWith(name: validRosterName);
          }
          if (u.name.trim() == 'المدير') {
            return u.copyWith(
              name: validRosterName.isNotEmpty ? validRosterName : 'عضو',
            );
          }
          return u;
        }
      }
      // ══ (2026-09-22) العضو بلا مستخدم مُعيَّن لا يُقفل بالكامل ══
      // الدور المحفوظ في سجل الجهاز (user_role/role) يمنح الصلاحيات
      // الافتراضية لدوره فوراً — بلا انتظار الشبكة — وهي نفسها التي
      // يرسلها المدير لاحقاً.
      final code = '${row['user_role'] ?? row['role'] ?? ''}'.trim();
      if (code.isNotEmpty) {
        final role = UserRole.values.firstWhere(
          (r) => r.code == code,
          orElse: () => UserRole.viewer,
        );
        return AppUser(
          id: uid,
          name: validRosterName.isNotEmpty ? validRosterName : 'عضو',
          role: role,
          permissions: defaultPerms(role),
          active: true,
          isMe: true,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        );
      }
    }

    // احتياطي سيادي: فحص المستخدم النشط المحدد كـ is_me = 1 في جدول users محلياً
    try {
      final db = await _db;
      final meUsers = await db.query(
        'users',
        where: "is_me = 1 AND COALESCE(deleted_at,'') = ''",
        limit: 1,
      );
      if (meUsers.isNotEmpty) {
        final u = AppUser.fromMap(meUsers.first);
        if (u.active) return u;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L1148', e, stackTrace: st);
    }

    return null;
  }

  Future<AppUser?> userById(int id) async {
    final db = await _db;
    final r = await db.query(
      'users',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (r.isEmpty) return null;
    return AppUser.fromMap(r.first);
  }

  /// تُستدعى على الجهاز المُضيف (المالك) عند استقبال طلب اقتران ناجح:
  /// يُحوّل الوضع إلى مُدار ويُسجّل الجهاز الجديد كعضو.
  Future<void> markAsHostAfterPairing(String newDeviceId) async {
    final db = await _db;
    // أنا المالك.
    if (_deviceId != null) {
      await db.update(
        'devices',
        {'is_owner': 1, 'is_paired': 1},
        where: 'id = ?',
        whereArgs: [_deviceId],
      );
    }
    await db.update(
      'devices',
      {'is_owner': 0, 'is_paired': 1},
      where: 'id = ?',
      whereArgs: [newDeviceId],
    );
    await db.insert(
        'sync_meta',
        {
          'key': 'workspaceMode',
          // توحيد التسمية: 'host' دائماً (كانت 'managed' قديماً).
          'value': WorkspaceMode.host.storageValue,
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  /// (دفعة 55 — المدير فقط) حل المجموعة محلياً بعد بث شواهد الطرد للسحابة:
  /// - دفاتر المدير (حسابات/عمليات/أصناف/سندات...) تبقى كما هي — لا تُمس.
  /// - تُحذف كل أجهزة الأعضاء من devices (يبقى جهاز المدير وحده مالكاً).
  /// - يُحذف كل المستخدمين عدا مستخدم المدير نفسه.
  /// - تُحذف كل المحادثات والرسائل (فردية وجماعية) — لم يعد ثمة أعضاء.
  /// - يُفرَّغ طابور المزامنة (لا وجهات باقية).
  /// - الوضع يعود standalone، ويمكن للمدير إنشاء مجموعة جديدة فوراً
  ///   بدعوات جديدة (رابط السحابة يبقى محفوظاً لإعادة الاستخدام).
  Future<void> dissolveGroupLocally() async {
    if (!await isWorkspaceOwner()) {
      throw StateError('حل المجموعة متاح لجهاز المدير فقط.');
    }
    final db = await _db;
    // هوية جهازنا: المصدر الأول إعداد sync.deviceId (الحقيقة المعلنة
    // للسحابة)، ثم الهوية الداخلية كاحتياط.
    final ownId = (await settings())['sync.deviceId'] ?? _deviceId ?? '';
    await db.transaction((txn) async {
      // أجهزة الأعضاء تُحذف نهائياً — جهازنا يبقى مالكاً نظيفاً.
      await txn.delete('devices', where: 'id <> ?', whereArgs: [ownId]);
      await txn.update(
        'devices',
        {
          'is_owner': 1,
          'is_paired': 1,
          'revoked_at': '',
          'expelled_at': '',
          'updated_at': DateTime.now().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [ownId],
      );
      // المستخدمون: يبقى مستخدم المدير (is_me) وحده.
      await txn.delete('users', where: 'is_me <> 1');
      // الدردشات كلها تسقط مع المجموعة.
      await txn.delete('messages');
      await txn.delete('conversations');
      // طابور المزامنة: لا وجهات باقية.
      await txn.delete('sync_queue');
      // الوضع مستقل.
      await txn.insert(
          'sync_meta', {'key': 'workspaceMode', 'value': 'standalone'},
          conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  /// العودة إلى الوضع المستقل (يُستخدم فقط بعد طرد المدير لنا أو كخطة استرداد).
  /// ملاحظة: لا يستطيع العضو طلب الخروج بنفسه — الطرد بيد المدير فقط.
  Future<void> _resetToStandalone({bool expelled = false}) async {
    exitVisitMode();
    String oldWs = (_workspaceId ?? '').trim();
    try {
      final stPrev = await settings();
      if (oldWs.isEmpty || oldWs == defaultWorkspaceId) {
        oldWs = (stPrev['sync.workspaceId'] ?? '').trim();
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L1249', e, stackTrace: st);
    }

    final devName = await deviceName(this);
    final adminPerms = defaultPerms(UserRole.admin);
    final permStr = expelled
        ? ''
        : adminPerms.entries.where((e) => e.value).map((e) => e.key).join(',');
    final newSecret = await SecretStore.protect(generateDeviceSecret());
    // (عزل المساحات) مساحة جديدة معزولة تماماً: البقاء على معرف مساحة
    // المجموعة السابقة كان يُبقي هذا الجهاز يكتب في مسارها السحابي.
    final freshWs = debugForceLegacyWorkspaceId
        ? defaultWorkspaceId
        : generateWorkspaceId();

    if (_databaseProvider == null) {
      try {
        await AppDatabase.instance.openForWorkspace(freshWs);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1266', e, stackTrace: st);
      }
      if (oldWs.isNotEmpty &&
          oldWs != defaultWorkspaceId &&
          oldWs != freshWs) {
        try {
          await AppDatabase.instance.deleteWorkspaceDatabaseFile(oldWs);
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L1272', e, stackTrace: st);
        }
      }
    }

    final db = await _db;
    try {
      await AppDatabase.ensureFullSchema(db);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L1279', e, stackTrace: st);
    }
    // (2026-09-22) إبطال الجلسة أولاً: تُصفّى هوية الحساب ورابط السحابة
    // قبل أي خطوة أخرى — حتى لا يلتقط التئام دور المدير (حساب مؤسسة +
    // standalone ⇒ host) أي قراءة عابرة لـ workspaceMode أثناء التصفير
    // فيعيد الجهاز المطرود host من جديد.
    try {
      await db.delete(
        'settings',
        where:
            "key IN ('has_completed_onboarding','onboardingCompleted','onboarding.done','cloudBackendUrl','cloudCode','cloudAutoSync','sync.workspaceId','account.type','account.email','email','creatorDeviceId','businessName','businessActivity','phone','whatsapp',?) OR key LIKE 'pendingJoin.%'",
        whereArgs: [accountModeKey],
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L1291', e, stackTrace: st);
    }
    await db.transaction((txn) async {
      const tables = [
        'accounts',
        'transactions',
        'transaction_items',
        'vouchers',
        'currencies',
        'categories',
        'item_categories',
        'sections',
        'items',
        'stock_moves',
        'cashbox_moves',
        'cashboxes',
        'expense_categories',
        'warehouse_transfer_items',
        'warehouse_transfers',
        'warehouse_stocks',
        'warehouses',
        'employee_ledger',
        'employees',
        'conversations',
        'messages',
        'work_shifts',
        'users',
        'user_permissions',
        'notifications',
        'templates',
        'trash',
        'activity',
        'operations',
        'sync_queue',
      ];
      for (final t in tables) {
        try {
          await txn.delete(t);
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L1328', e, stackTrace: st);
        }
      }
      try {
        await txn.delete('devices');
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1332', e, stackTrace: st);
      }
      // مساحة العمل الجديدة تحل محل القديمة (حذف ثم إدراج يرضي FK).
      try {
        await txn.delete('workspaces');
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1336', e, stackTrace: st);
      }
      final now = DateTime.now().toIso8601String();
      try {
        await txn.insert('workspaces', {
          'id': freshWs,
          'name': 'متجري',
          'owner_google_id': '',
          'owner_email': '',
          'owner_name': '',
          'created_at': now,
          'updated_at': now,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1348', e, stackTrace: st);
      }
      try {
        await txn.insert('devices', {
          'id': _deviceId,
          'workspace_id': freshWs,
          'name': devName,
          'platform': Platform.operatingSystem,
          'is_paired': expelled ? 0 : 1,
          'is_owner': expelled ? 0 : 1,
          'auth_secret': newSecret,
          'revoked_at': expelled ? now : '',
          'expelled_at': expelled ? now : '',
          'last_seen_at': now,
          'last_sync_at': '',
          'created_at': now,
          'updated_at': now,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1365', e, stackTrace: st);
      }
      try {
        await txn.insert('users', {
          'name': expelled ? 'مستخدم' : 'المدير',
          'role': expelled ? 'viewer' : 'admin',
          'pin': '',
          'password': '',
          'permissions': permStr,
          'is_me': 1,
          'active': 1,
          'workspace_id': freshWs,
          'deleted_at': '',
          'created_at': now,
          'updated_at': now,
        });
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1380', e, stackTrace: st);
      }
      try {
        await txn.delete(
          'sync_meta',
          where:
              "key LIKE 'last_synced_cursor%' OR key LIKE 'lastCloudTs:%' OR key LIKE 'lastRosterPush:%' OR key LIKE 'lastLanTs:%' OR key = 'ownerDeviceId' OR key = 'selfRevoked' OR key = ?",
          whereArgs: [_kActiveOperatorMetaKey],
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1388', e, stackTrace: st);
      }
      try {
        await txn.insert(
            'sync_meta',
            {
              'key': 'workspaceMode',
              'value': 'standalone',
            },
            conflictAlgorithm: ConflictAlgorithm.replace);
        if (expelled) {
          await txn.insert(
              'sync_meta',
              {
                'key': 'workspaceStatus',
                'value': 'expelled',
              },
              conflictAlgorithm: ConflictAlgorithm.replace);
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1406', e, stackTrace: st);
      }
      try {
        await AppDatabase.migrateToV35(txn, workspaceId: freshWs);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1409', e, stackTrace: st);
      }
    });
    _workspaceId = freshWs;
    try {
      await setSetting('sync.workspaceId', freshWs);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L1414', e, stackTrace: st);
    }
    _currentUserId = null;
    _activeOperatorUserId = null;
    final me = await currentUser();
    _currentUserId = me?.id;
  }

  /// عزل مساحة العمل وتصفير البيانات المحلية عند تسجيل الخروج أو تبديل البريد الإلكتروني
  /// إلى حساب جديد غير عضو في المنشأة السابقة، مع ربط قاعدة البيانات المحلية بالمساحة الجديدة.
  Future<String> isolateForWorkspaceSwitch({
    String? targetWorkspaceId,
    bool resetOnboarding = true,
  }) async {
    Map<String, String> prevSt = const {};
    try {
      prevSt = await settings();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L1430', e, stackTrace: st);
    }
    final savedBackendUrl = (prevSt['cloudBackendUrl'] ?? '').trim();
    final savedLastEmail = (prevSt['account.lastOwnerEmail'] ??
            prevSt['account.email'] ??
            prevSt['email'] ??
            '')
        .trim()
        .toLowerCase();
    final savedLastUid =
        (prevSt['account.lastOwnerUid'] ?? prevSt['account.uid'] ?? '').trim();
    final savedDeviceId =
        (prevSt['sync.deviceId'] ?? _deviceId ?? '').trim();
    final savedHwFp = (prevSt['sync.hwFingerprint'] ?? '').trim();

    final freshWs = (targetWorkspaceId != null &&
            targetWorkspaceId.trim().isNotEmpty &&
            targetWorkspaceId.trim() != defaultWorkspaceId)
        ? targetWorkspaceId.trim()
        : (debugForceLegacyWorkspaceId
            ? defaultWorkspaceId
            : generateWorkspaceId());

    if (_databaseProvider == null) {
      try {
        await AppDatabase.instance.openForWorkspace(freshWs);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1455', e, stackTrace: st);
      }
    }
    final db = await _db;
    try {
      await AppDatabase.ensureFullSchema(db);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L1460', e, stackTrace: st);
    }
    String devName = 'جهاز';
    try {
      devName = await deviceName(this);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L1464', e, stackTrace: st);
    }
    final adminPerms = defaultPerms(UserRole.admin);
    final permStr =
        adminPerms.entries.where((e) => e.value).map((e) => e.key).join(',');
    final newSecret = await SecretStore.protect(generateDeviceSecret());

    await db.transaction((txn) async {
      const tables = [
        'accounts',
        'transactions',
        'transaction_items',
        'vouchers',
        'currencies',
        'categories',
        'item_categories',
        'sections',
        'items',
        'item_valuations',
        'stock_moves',
        'cashbox_moves',
        'cashboxes',
        'expense_categories',
        'warehouse_transfer_items',
        'warehouse_transfers',
        'warehouse_stocks',
        'warehouses',
        'employee_ledger',
        'employees',
        'reminders',
        'work_shifts',
        'conversations',
        'messages',
        'users',
        'user_permissions',
        'notifications',
        'templates',
        'trash',
        'activity',
        'operations',
        'sync_queue',
        'devices',
        'workspaces',
      ];
      await AppDatabase.runWithStockMoveResetAllowed(txn, () async {
        for (final t in tables) {
          try {
            await txn.delete(t);
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('repo.L1511', e, stackTrace: st);
          }
        }
      });
      final now = DateTime.now().toIso8601String();
      try {
        await txn.insert('workspaces', {
          'id': freshWs,
          'name': 'متجري',
          'owner_google_id': '',
          'owner_email': '',
          'owner_name': '',
          'created_at': now,
          'updated_at': now,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1525', e, stackTrace: st);
      }
      if (_deviceId != null && _deviceId!.isNotEmpty) {
        try {
          await txn.insert('devices', {
            'id': _deviceId,
            'workspace_id': freshWs,
            'name': devName,
            'platform': Platform.operatingSystem,
            'is_paired': 1,
            'is_owner': 1,
            'auth_secret': newSecret,
            'revoked_at': '',
            'expelled_at': '',
            'last_seen_at': now,
            'last_sync_at': '',
            'created_at': now,
            'updated_at': now,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L1543', e, stackTrace: st);
        }
      }
      try {
        await txn.insert('users', {
          'name': 'المدير',
          'role': 'admin',
          'pin': '',
          'password': '',
          'permissions': permStr,
          'is_me': 1,
          'active': 1,
          'workspace_id': freshWs,
          'deleted_at': '',
          'created_at': now,
          'updated_at': now,
        });
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1559', e, stackTrace: st);
      }
      try {
        await txn.delete(
          'sync_meta',
          where:
              "key LIKE 'last_synced_cursor%' OR key LIKE 'lastCloudTs:%' OR key LIKE 'lastRosterPush:%' OR key LIKE 'lastLanTs:%' OR key = 'ownerDeviceId' OR key = ?",
          whereArgs: [_kActiveOperatorMetaKey],
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1567', e, stackTrace: st);
      }
      try {
        await txn.insert(
          'sync_meta',
          {
            'key': 'workspaceMode',
            'value': 'standalone',
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1577', e, stackTrace: st);
      }
      try {
        await txn.delete(
          'settings',
          where:
              "key IN ('businessName','businessActivity','address','phone','whatsapp','user.phone','account.name','profile.owner_name','account.email','email','user.email','company.email','account.photoPath','org.icon.b64','logo','sync.workspaceId','creatorDeviceId') OR key LIKE 'pendingJoin.%'",
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1584', e, stackTrace: st);
      }
      if (resetOnboarding) {
        try {
          await txn.delete(
            'settings',
            where: "key IN ('has_completed_onboarding','onboarding.done')",
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L1591', e, stackTrace: st);
        }
      }
      try {
        await AppDatabase.migrateToV35(txn, workspaceId: freshWs);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1595', e, stackTrace: st);
      }
      try {
        await AppDatabase.migrateToV36(txn, workspaceId: freshWs);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1598', e, stackTrace: st);
      }
    });

    _workspaceId = freshWs;
    try {
      await setSetting('sync.workspaceId', freshWs);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L1604', e, stackTrace: st);
    }
    if (savedBackendUrl.isNotEmpty) {
      try {
        await setSetting('cloudBackendUrl', savedBackendUrl);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1608', e, stackTrace: st);
      }
    }
    if (savedLastEmail.isNotEmpty) {
      try {
        await setSetting('account.lastOwnerEmail', savedLastEmail);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1613', e, stackTrace: st);
      }
    }
    if (savedLastUid.isNotEmpty) {
      try {
        await setSetting('account.lastOwnerUid', savedLastUid);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1618', e, stackTrace: st);
      }
    }
    if (savedDeviceId.isNotEmpty) {
      _deviceId = savedDeviceId;
      try {
        await setSetting('sync.deviceId', savedDeviceId);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1624', e, stackTrace: st);
      }
    }
    if (savedHwFp.isNotEmpty) {
      try {
        await setSetting('sync.hwFingerprint', savedHwFp);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1629', e, stackTrace: st);
      }
    }
    _currentUserId = null;
    _activeOperatorUserId = null;
    exitVisitMode();
    try {
      final me = await currentUser();
      _currentUserId = me?.id;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L1637', e, stackTrace: st);
    }
    return freshWs;
  }

  /// مسح كل البيانات المحلية على العضو الجديد ليستبدلها بنسخة المضيف.
  /// العملية داخل transaction لضمان النزاهة.
  Future<void> wipeLocalDataForJoin() async {
    exitVisitMode();
    _currentUserId = null;
    _activeOperatorUserId = null;
    final db = await _db;
    await db.transaction((txn) async {
      const entityTables = [
        'accounts',
        'transactions',
        'transaction_items',
        'vouchers',
        'currencies',
        'categories',
        'item_categories',
        'sections',
        'items',
        'item_valuations',
        'stock_moves',
        'cashbox_moves',
        'cashboxes',
        'expense_categories',
        'warehouse_transfer_items',
        'warehouse_transfers',
        'warehouse_stocks',
        'warehouses',
        'employee_ledger',
        'employees',
        'reminders',
        'work_shifts',
        'conversations',
        'messages',
        'users',
        'user_permissions',
        'notifications',
        'trash',
        'activity',
        'operations',
        'sync_queue',
      ];
      await AppDatabase.runWithStockMoveResetAllowed(txn, () async {
        for (final t in entityTables) {
          try {
            await txn.delete(t);
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('repo.L1686', e, stackTrace: st);
          }
        }
      });
      // لا نحذف devices (يبقى سجلنا وسجل المضيف)، ولا نحذف workspace ولا sync_meta.
      // جهازي لم يعد مالكاً.
      if (_deviceId != null) {
        try {
          await txn.update(
            'devices',
            {'is_owner': 0, 'user_id': null, 'is_paired': 1},
            where: 'id = ?',
            whereArgs: [_deviceId],
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L1699', e, stackTrace: st);
        }
      }
      try {
        await txn.delete(
          'sync_meta',
          where: 'key = ?',
          whereArgs: [_kActiveOperatorMetaKey],
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1707', e, stackTrace: st);
      }
      // ضبط الوضع كـ عضو.
      try {
        await txn.insert(
            'sync_meta',
            {
              'key': 'workspaceMode',
              'value': 'member',
            },
            conflictAlgorithm: ConflictAlgorithm.replace);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L1717', e, stackTrace: st);
      }
    });
  }

  /// يحلّ معرّف المشغّل الفعلي حتى بعد إعادة تشغيل التطبيق قبل تهيئة الذاكرة.
  Future<int?> _effectiveActorUserId({DatabaseExecutor? executor}) async {
    if (_activeOperatorUserId != null && _activeOperatorUserId! > 0) {
      return _activeOperatorUserId;
    }
    try {
      final db = executor ?? await _db;
      final rows = await db.query(
        'sync_meta',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: [_kActiveOperatorMetaKey],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        final parsed = int.tryParse('${rows.first['value'] ?? ''}'.trim());
        if (parsed != null && parsed > 0) {
          _activeOperatorUserId = parsed;
          return parsed;
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L1742', e, stackTrace: st);
    }
    try {
      final db = executor ?? await _db;
      final rows = await db.query(
        'users',
        columns: ['id'],
        where: "is_me = 1 AND COALESCE(deleted_at,'') = ''",
        limit: 1,
      );
      if (rows.isNotEmpty) {
        final uid = (rows.first['id'] as num?)?.toInt();
        if (uid != null && uid > 0) {
          _currentUserId = uid;
          return uid;
        }
      }
      final devId = (_deviceId ?? '').trim();
      if (devId.isNotEmpty) {
        final devRows = await db.query(
          'devices',
          columns: ['user_id'],
          where: 'id = ? AND user_id IS NOT NULL',
          whereArgs: [devId],
          limit: 1,
        );
        final devUid = devRows.isNotEmpty
            ? (devRows.first['user_id'] as num?)?.toInt()
            : null;
        if (devUid != null && devUid > 0) {
          final activeU = await db.query(
            'users',
            columns: ['id'],
            where: "id = ? AND COALESCE(deleted_at,'') = ''",
            whereArgs: [devUid],
            limit: 1,
          );
          if (activeU.isNotEmpty) {
            _currentUserId = devUid;
            return devUid;
          }
        }
      }
      if (_currentUserId != null && _currentUserId! > 0) return _currentUserId;
      final singleActive = await db.query(
        'users',
        columns: ['id'],
        where: "COALESCE(deleted_at,'') = '' AND COALESCE(active, 1) = 1",
        limit: 2,
      );
      if (singleActive.length == 1) {
        final uid = (singleActive.first['id'] as num?)?.toInt();
        if (uid != null && uid > 0) return uid;
      }
    } catch (_) {
      if (_currentUserId != null && _currentUserId! > 0) return _currentUserId;
    }
    return null;
  }

  /// مسجّل جديد داخل معاملة.
  Future<SyncRecorder> newRecorder(Transaction txn) async {
    final actorId = await _effectiveActorUserId(executor: txn);
    return SyncRecorder(
      db: txn,
      deviceId: requireDeviceId,
      workspaceId: requireWorkspaceId,
      userId: actorId,
    );
  }

  /// مسجّل بسيط خارج المعاملة — يُستخدم كحل آمن بعد الحفظ دون إعادة هيكلة الدوال.
  /// (W-1) عند استدعائه داخل db.transaction مرّر executor: txn ليُسجَّل
  /// في نفس المعاملة — فلا يُكتب سجل المزامنة إلا إذا نجح الحفظ نفسه.
  Future<void> queueOperation({
    required EntityKind entityType,
    required String entityId,
    required OpKind opType,
    required Map<String, Object?> payload,
    DatabaseExecutor? executor,
  }) async {
    final db = executor ?? await _db;
    final actorId = await _effectiveActorUserId(executor: db);
    final rec = SyncRecorder(
      db: db,
      deviceId: requireDeviceId,
      workspaceId: requireWorkspaceId,
      userId: actorId,
    );
    await rec.record(
      entityType: entityType,
      entityId: entityId,
      opType: opType,
      payload: payload,
    );
  }

  // ==================== الحسابات ====================

  Future<List<Account>> accounts({
    bool includeArchived = false,
    bool includeDeleted = false,
  }) async {
    final db = await _db;
    final where = StringBuffer(
      includeArchived
          ? "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?"
          : "archived = 0 AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
    );
    if (!includeDeleted) where.write(" AND COALESCE(deleted_at,'') = ''");
    final ws = requireWorkspaceId;
    final rows = await db.query(
      'accounts',
      where: where.toString(),
      whereArgs: [ws, ws],
      orderBy: 'name COLLATE NOCASE ASC',
    );
    return rows.map(Account.fromMap).toList();
  }

  Future<Account?> account(int id) async {
    final db = await _db;
    final r = await db.query('accounts', where: 'id = ?', whereArgs: [id]);
    if (r.isEmpty) return null;
    final acc = Account.fromMap(r.first);
    final bal = await balanceOf(acc);
    return acc.copyWith(balance: bal);
  }

  /// إعادة حساب وتصحيح رصيد العميل استناداً للعمليات الحقيقية مع استبعاد أي فواتير نقدية:
  /// Customer Balance = OpeningBalance + SUM(حركات الآجل والمتبقي غير المسدد) - SUM(سندات القبض)
  Future<double> recalculateCustomerBalance(int customerId) async {
    final db = await _db;
    final r = await db.query('accounts', where: 'id = ?', whereArgs: [customerId]);
    if (r.isEmpty) return 0.0;
    final acc = Account.fromMap(r.first);
    final accCur = acc.currency.trim().toUpperCase();
    final txs = await transactions(accountId: customerId);
    double creditSalesAndDebits = 0.0;
    double receiptsAndCredits = 0.0;
    for (final t in txs) {
      final tCur = t.currency.trim().toUpperCase();
      final sameCur = tCur.isEmpty || accCur.isEmpty || tCur == accCur;
      if (t.accountId == customerId) {
        // منع خلط العملات المختلفة جبرياً في رصيد العميل
        if (!sameCur) continue;
        // استبعاد الفواتير النقدية تماماً (OpType.revenue / OpType.expense)
        if (t.type == OpType.revenue || t.type == OpType.expense) {
          continue;
        }
        if (t.type == OpType.debit || t.type == OpType.outflow) {
          creditSalesAndDebits += t.amount;
        } else if (t.type == OpType.credit || t.type == OpType.inflow) {
          receiptsAndCredits += t.amount;
        } else if (t.type == OpType.settle) {
          if (t.sign == '-') {
            receiptsAndCredits += t.amount;
          } else {
            creditSalesAndDebits += t.amount;
          }
        }
      }
      if (t.type == OpType.transfer) {
        if (t.fromId == customerId &&
            _canApplyTxToAccount(t, customerId, accCur)) {
          receiptsAndCredits += t.amount;
        }
        if (t.toId == customerId &&
            _canApplyTxToAccount(t, customerId, accCur)) {
          creditSalesAndDebits += sameCur ? t.amount : (t.amount * t.rate);
        }
      }
    }
    final rawBalance =
        acc.openingBalance + creditSalesAndDebits - receiptsAndCredits;
    return Fmt.roundMoney(rawBalance, await _decimalsOf(acc.currency));
  }

  /// تصحيح شامل لأرصدة جميع العملاء واستبعاد أي أثر للفواتير النقدية السابقة.
  Future<Map<int, double>> sanitizeAllCustomerBalances() async {
    final allAccs = await accounts(includeArchived: true);
    final result = <int, double>{};
    for (final a in allAccs) {
      if (a.id != null && a.kind == AccountKind.customer) {
        result[a.id!] = await recalculateCustomerBalance(a.id!);
      }
    }
    return result;
  }

  Future<int> saveAccount(Account a) async {
    _ensureNotVisitMode();
    await _ensureCan(a.id == null ? 'add_tx' : 'edit_tx');
    final enforcedAuditDays = await _activeAuditLockDaysIfEnforced();
    final db = await _db;
    final id = await db.transaction<int>((txn) async {
      final map = a.toMap();
      map['workspace_id'] = requireWorkspaceId;
      map.remove('id');
      map['updated_at'] = DateTime.now().toIso8601String();
      late int newId;
      late OpKind op;
      if (a.id == null) {
        map['id'] = newGlobalId();
        newId = await txn.insert('accounts', map);
        op = OpKind.create;
      } else {
        newId = a.id!;
        final existingRows = await txn.query(
          'accounts',
          columns: const <String>[
            'currency',
            'opening_balance',
            'image',
            'is_suspended',
            'suspended_at',
            'suspended_reason',
            'suspended_by',
          ],
          where: 'id = ?',
          whereArgs: [newId],
          limit: 1,
        );
        if (existingRows.isNotEmpty) {
          final prev = existingRows.first;
          // [LED-C2] حماية حقول الإيقاف الائتماني المقصورة على المالك عند تعديل بيانات الحساب
          map['is_suspended'] = prev['is_suspended'] ?? 0;
          map['suspended_at'] = prev['suspended_at'] ?? '';
          map['suspended_reason'] = prev['suspended_reason'] ?? '';
          map['suspended_by'] = prev['suspended_by'];
          if ('${map['image'] ?? ''}'.trim().isEmpty &&
              '${prev['image'] ?? ''}'.trim().isNotEmpty) {
            map['image'] = prev['image'];
          }
          // [LED-M1] منع تغيير عملة حساب مرتبط بعمليات، وحماية الرصيد الافتتاحي ضمن القفل التاريخي
          final oldCur = '${prev['currency'] ?? ''}'.trim().toUpperCase();
          final newCur = a.currency.trim().toUpperCase();
          final oldOpening =
              ((prev['opening_balance'] as num?) ?? 0).toDouble();
          final curChanged =
              oldCur.isNotEmpty && newCur.isNotEmpty && oldCur != newCur;
          final openingChanged = (oldOpening - a.openingBalance).abs() > 1e-6;
          if (curChanged) {
            final activeCount = Sqflite.firstIntValue(await txn.rawQuery(
                  "SELECT COUNT(*) FROM transactions WHERE (account_id = ? OR from_id = ? OR to_id = ?) AND COALESCE(deleted_at, '') = '' AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
                  [newId, newId, newId, requireWorkspaceId, requireWorkspaceId],
                )) ??
                0;
            if (activeCount > 0) {
              throw StateError(
                'لا يمكن تغيير عملة حساب مرتبط بعمليات مالية مسجلة.',
              );
            }
          }
          if ((curChanged || openingChanged) && enforcedAuditDays > 0) {
            final effectiveNow = await _effectiveAuditNow(txn);
            final txDates = await txn.query(
              'transactions',
              columns: const <String>['date'],
              where:
                  "(account_id = ? OR from_id = ? OR to_id = ?) AND COALESCE(deleted_at, '') = ''",
              whereArgs: [newId, newId, newId],
            );
            for (final r in txDates) {
              final d = safeParseNullableDateTime(r['date']);
              if (d != null &&
                  effectiveNow.difference(d).inDays >= enforcedAuditDays) {
                throw StateError(
                  'لا يمكن تعديل العملة أو الرصيد الافتتاحي لحساب لديه عمليات ضمن فترة القفل ($enforcedAuditDays يوماً). يتطلب صلاحية المدير.',
                );
              }
            }
          }
        }
        await txn.update('accounts', map, where: 'id = ?', whereArgs: [newId]);
        op = OpKind.update;
      }
      await (await newRecorder(txn)).record(
        entityType: EntityKind.account,
        entityId: '$newId',
        opType: op,
        payload: {...map, 'id': newId},
      );
      final actorName = await _resolveActorName(txn);
      await txn.insert(
          'activity',
          {
            'text': op == OpKind.create
                ? 'إضافة حساب: ${a.name}'
                : 'تعديل حساب: ${a.name}',
            'ref_type': 'account',
            'ref_id': '$newId',
            'user_name': actorName,
            'workspace_id': requireWorkspaceId,
            'created_at': DateTime.now().toIso8601String(),
          },
          conflictAlgorithm: ConflictAlgorithm.ignore);
      return newId;
    });
    return id;
  }

  /// الأرشفة بدل الحذف — كما في نسخة الويب.
  Future<void> archiveAccount(int id, bool archived) async {
    _ensureNotVisitMode();
    final db = await _db;
    final now = DateTime.now().toIso8601String();
    await db.transaction((txn) async {
      await txn.update(
        'accounts',
        {'archived': archived ? 1 : 0, 'updated_at': now},
        where: 'id = ?',
        whereArgs: [id],
      );
      final rec = await newRecorder(txn);
      final row = (await txn.query(
        'accounts',
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      ))
          .first;
      await rec.record(
        entityType: EntityKind.account,
        entityId: '$id',
        opType: OpKind.update,
        payload: Map<String, Object?>.from(row),
      );
    });
    await logActivity(
      archived ? 'أرشفة حساب' : 'استعادة حساب',
      'account',
      '$id',
    );
  }

  /// إيقاف أو إعادة تفعيل البيع الآجل المؤقت لحساب عميل (مدير المنشأة فقط).
  Future<void> setAccountCreditSuspended(
    int accountId, {
    required bool suspended,
    String reason = '',
  }) async {
    _ensureNotVisitMode();
    if (!await isWorkspaceOwner()) {
      throw StateError(
        'إيقاف أو إعادة تفعيل البيع الآجل متاح لمدير المنشأة فقط.',
      );
    }
    final db = await _db;
    final nowIso = DateTime.now().toIso8601String();
    late String accName;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'accounts',
        where: 'id = ?',
        whereArgs: [accountId],
        limit: 1,
      );
      if (rows.isEmpty) {
        throw StateError('الحساب غير موجود.');
      }
      accName = '${rows.first['name'] ?? ''}';
      final actorId = await _effectiveActorUserId(executor: txn);
      final patch = <String, Object?>{
        'is_suspended': suspended ? 1 : 0,
        'suspended_at': suspended ? nowIso : '',
        'suspended_reason': suspended ? reason.trim() : '',
        'suspended_by': suspended ? actorId : null,
        'updated_at': nowIso,
      };
      await txn.update(
        'accounts',
        patch,
        where: 'id = ?',
        whereArgs: [accountId],
      );
      final rec = SyncRecorder(
        db: txn,
        deviceId: requireDeviceId,
        workspaceId: requireWorkspaceId,
        userId: actorId,
      );
      await rec.record(
        entityType: EntityKind.account,
        entityId: '$accountId',
        opType: OpKind.update,
        payload: {...rows.first, ...patch, 'id': accountId},
      );
      await logActivityTx(
        txn,
        suspended
            ? 'إيقاف البيع الآجل مؤقتاً للحساب: $accName'
            : 'إعادة تفعيل البيع الآجل للحساب: $accName',
        'account',
        '$accountId',
      );
    });
    await notify(
      title: suspended
          ? 'تم إيقاف البيع الآجل للحساب: $accName'
          : 'تم إعادة تفعيل البيع الآجل للحساب: $accName',
      body: suspended && reason.trim().isNotEmpty
          ? 'السبب: ${reason.trim()}'
          : (suspended
              ? 'سيبقى البيع النقدي وسداد الأرصدة متاحين لهذا الحساب.'
              : 'أصبح البيع الآجل متاحاً مرة أخرى لهذا الحساب.'),
      kind: suspended ? 'warning' : 'info',
      entityType: 'account',
      entityId: '$accountId',
    );
  }

  /// إرسال طلب لمدير المنشأة لإعادة تفعيل البيع الآجل لحساب موقوف (متاح للأعضاء).
  Future<void> requestCreditReactivation(
    int accountId, {
    String note = '',
  }) async {
    _ensureNotVisitMode();
    final acc = await account(accountId);
    if (acc == null) throw StateError('الحساب غير موجود.');
    final me = await currentUser();
    final requester = (me?.name ?? '').trim().isNotEmpty
        ? me!.name.trim()
        : 'أحد أعضاء المنشأة';
    final payloadJson = jsonEncode({
      'accountId': accountId,
      'accountName': acc.name,
      'requester': requester,
      'note': note.trim(),
      'requestedAt': DateTime.now().toIso8601String(),
    });
    final key = 'credit_reactivate_req:$accountId';
    await setSetting(key, payloadJson);
    try {
      await queueOperation(
        entityType: EntityKind.setting,
        entityId: key,
        opType: OpKind.settings,
        payload: {'key': key, 'value': payloadJson},
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L2181', e, stackTrace: st);
    }
    await logActivity(
      'طلب إعادة تفعيل البيع الآجل للحساب: ${acc.name}',
      'account',
      '$accountId',
    );
    await notify(
      title: 'تم إرسال طلب إعادة تفعيل البيع الآجل',
      body: 'العميل: ${acc.name} — بانتظار موافقة مدير المنشأة.',
      kind: 'info',
      entityType: 'account',
      entityId: '$accountId',
    );
  }

  /// يفحص تلقائياً بعد أي سداد/تخفيض مديونية ما إذا كان رصيد العميل الموقوف قد أصبح صفراً
  /// أو سالباً (له) في جميع العملات النشطة، ويعيد تفعيل البيع الآجل ذرياً مع المزامنة.
  Future<({int accountId, String accountName})?>
      _autoReactivateCreditIfSettledInTxn(
    DatabaseExecutor txn,
    SyncRecorder rec,
    int accountId,
    String nowIso,
  ) async {
    final accRows = await txn.query(
      'accounts',
      where: 'id = ?',
      whereArgs: [accountId],
      limit: 1,
    );
    if (accRows.isEmpty) return null;
    final accRow = accRows.first;
    final isSuspended = ((accRow['is_suspended'] as num?)?.toInt() ?? 0) == 1;
    if (!isSuspended) return null;

    final acc = Account.fromMap(accRow);
    final accCur = acc.currency.trim().toUpperCase();
    final balByCur = <String, double>{accCur: acc.openingBalance};
    final txRows = await txn.query(
      'transactions',
      columns: const <String>[
        'id',
        'account_id',
        'account_kind',
        'type',
        'amount',
        'currency',
        'sign',
        'from_id',
        'to_id',
        'rate',
        'date',
        'created_at',
        'updated_at',
      ],
      where:
          "COALESCE(deleted_at,'') = '' AND (account_id = ? OR from_id = ? OR to_id = ?)",
      whereArgs: [accountId, accountId, accountId],
    );
    for (final r in txRows) {
      final t = Tx.fromMap(r);
      final rawCur = t.currency.trim().toUpperCase();
      final tCur = rawCur.isEmpty ? accCur : rawCur;
      if (t.type != OpType.transfer) {
        final eff = t.effectOn(accountId);
        if (eff != null) {
          balByCur[tCur] = (balByCur[tCur] ?? 0.0) + eff;
        }
      } else {
        if (t.fromId == accountId) {
          balByCur[tCur] = (balByCur[tCur] ?? 0.0) - t.amount;
        }
        if (t.toId == accountId) {
          if (tCur == accCur || t.rate <= 0) {
            balByCur[tCur] = (balByCur[tCur] ?? 0.0) + t.amount;
          } else {
            balByCur[accCur] = (balByCur[accCur] ?? 0.0) + (t.amount * t.rate);
          }
        }
      }
    }

    final allSettled = balByCur.values.every((b) => b <= 0.0001);
    if (!allSettled) return null;

    final patch = <String, Object?>{
      'is_suspended': 0,
      'suspended_at': '',
      'suspended_reason': 'سداد الرصيد بالكامل (تفعيل تلقائي)',
      'suspended_by': null,
      'updated_at': nowIso,
    };
    await txn.update(
      'accounts',
      patch,
      where: 'id = ?',
      whereArgs: [accountId],
    );
    await rec.record(
      entityType: EntityKind.account,
      entityId: '$accountId',
      opType: OpKind.update,
      payload: {...accRow, ...patch, 'id': accountId},
    );
    await logActivityTx(
      txn,
      'تفعيل البيع الآجل تلقائياً بعد سداد رصيد: ${acc.name}',
      'account',
      '$accountId',
    );
    return (accountId: accountId, accountName: acc.name);
  }

  /// يحصي عدد العمليات النشطة (غير المحذوفة) المرتبطة بهذا الحساب.
  Future<int> countActiveAccountTransactions(int id) async {
    final db = await _db;
    final rows = await db.rawQuery(
      "SELECT COUNT(*) AS c FROM transactions WHERE account_id = ? AND COALESCE(deleted_at, '') = '' AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
      [id, requireWorkspaceId, requireWorkspaceId],
    );
    return (rows.first['c'] as num?)?.toInt() ?? 0;
  }

  /// حذف ناعم (soft delete): لا يُحذف السجل فعليًا، بل يوضع deleted_at.
  /// يُضاف سجل متوافق مع جدول trash القديم لاستمرار عمل شاشة سلة المحذوفات.
  Future<void> deleteAccount(int id) async {
    _ensureNotVisitMode();
    await _ensureCan('delete_tx');
    final db = await _db;
    final now = DateTime.now().toIso8601String();
    final a = await account(id);
    if (a == null) return;
    final activeTxCount = await countActiveAccountTransactions(id);
    if (activeTxCount > 0) {
      debugPrint(
        'Repo.deleteAccount: deleting account #$id (${a.name}) with $activeTxCount active transaction(s)',
      );
    }
    await db.transaction((txn) async {
      final actorId = await _effectiveActorUserId(executor: txn);
      await txn.update(
        'accounts',
        {'deleted_at': now, 'deleted_by': actorId, 'updated_at': now},
        where: 'id = ?',
        whereArgs: [id],
      );
      final updated = (await txn.query(
        'accounts',
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      ))
          .first;
      await (await newRecorder(txn)).record(
        entityType: EntityKind.account,
        entityId: '$id',
        opType: OpKind.delete_,
        payload: Map<String, Object?>.from(updated),
      );
      await txn.insert('trash', {
        'store': 'accounts',
        'payload': jsonEncode(a.toMap()),
        'label': 'حساب: ${a.name}',
        'created_at': now,
      });
    });
    final suffix =
        activeTxCount > 0 ? ' (يضم $activeTxCount عملية نشطة)' : '';
    await logActivity('حذف حساب: ${a.name}$suffix', 'account', '$id');
  }

  // ==================== العمليات ====================

  Future<Tx?> transactionById(int id) async {
    final db = await _db;
    final rows = await db.query('transactions',
        where: "id = ? AND COALESCE(deleted_at,'') = ''",
        whereArgs: [id],
        limit: 1);
    return rows.isEmpty ? null : Tx.fromMap(rows.first);
  }

  /// يجلب أحدث معرّفات الحسابات ذات المبيعات الآجلة (debit) مباشرةً دون مسح الجدول كاملاً.
  Future<List<int>> recentDebtorAccountIds({int limit = 3}) async {
    final db = await _db;
    final rows = await db.rawQuery('''
      SELECT account_id
      FROM transactions
      WHERE type = 'debit'
        AND account_id IS NOT NULL
        AND COALESCE(deleted_at, '') = ''
        AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?
      GROUP BY account_id
      ORDER BY MAX(date) DESC, MAX(id) DESC
      LIMIT ?
    ''', [requireWorkspaceId, requireWorkspaceId, limit]);
    return rows
        .map((r) => r['account_id'] as int?)
        .whereType<int>()
        .toList();
  }

  /// (3.98.40 / الملاحظة 2) جلب اقتراحات البيان/الوصف للعمليات:
  /// تبدأ بالبحث بمطابقة البادئة أو الجزئية لما يكتبه المستخدم مع إعطاء
  /// الأولوية للبيانات السابقة لنفس الحساب المحدد ثم الأكثر تكراراً واستخداماً.
  Future<List<String>> transactionDescriptionSuggestions({
    String query = '',
    int? accountId,
    int limit = 8,
  }) async {
    final db = await _db;
    final q = query.trim();
    final result = <String>[];
    final seen = <String>{};

    void addUnique(String val) {
      final clean = val.trim();
      if (clean.length >= 2 && !seen.contains(clean)) {
        seen.add(clean);
        result.add(clean);
      }
    }

    // 1) الاقتراحات السابقة لنفس الحساب أولاً
    if (accountId != null && accountId > 0) {
      final activeWs = requireWorkspaceId;
      final whereParts = <String>[
        "(account_id = ? OR from_id = ? OR to_id = ?)",
        "COALESCE(deleted_at, '') = ''",
        "TRIM(COALESCE(description, '')) <> ''",
        "(COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? OR ? = 'default' OR COALESCE(NULLIF(TRIM(workspace_id), ''), 'default') = 'default')",
      ];
      final args = <dynamic>[accountId, accountId, accountId, activeWs, activeWs, activeWs];
      if (q.isNotEmpty) {
        whereParts.add("description LIKE ?");
        args.add('%$q%');
      }
      final rows = await db.rawQuery('''
        SELECT description, COUNT(*) as cnt
        FROM transactions
        WHERE ${whereParts.join(' AND ')}
        GROUP BY description
        ORDER BY cnt DESC, MAX(id) DESC
        LIMIT ?
      ''', [...args, limit]);
      for (final r in rows) {
        addUnique('${r['description'] ?? ''}');
        if (result.length >= limit) return result;
      }
    }

    // 2) الاقتراحات العامة لبقية العمليات (الأكثر تكراراً)
    final activeWsGen = requireWorkspaceId;
    final wherePartsGen = <String>[
      "COALESCE(deleted_at, '') = ''",
      "TRIM(COALESCE(description, '')) <> ''",
      "(COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? OR ? = 'default' OR COALESCE(NULLIF(TRIM(workspace_id), ''), 'default') = 'default')",
    ];
    final argsGen = <dynamic>[activeWsGen, activeWsGen, activeWsGen];
    if (q.isNotEmpty) {
      wherePartsGen.add("description LIKE ?");
      argsGen.add('%$q%');
    }
    final rowsGen = await db.rawQuery('''
      SELECT description, COUNT(*) as cnt
      FROM transactions
      WHERE ${wherePartsGen.join(' AND ')}
      GROUP BY description
      ORDER BY cnt DESC, MAX(id) DESC
      LIMIT ?
    ''', [...argsGen, limit * 2]);
    for (final r in rowsGen) {
      addUnique('${r['description'] ?? ''}');
      if (result.length >= limit) break;
    }

    return result;
  }

  Future<void> updateTxImage(int id, String path) async {
    _ensureNotVisitMode();
    await _ensureCan('edit_tx');
    final db = await _db;
    final mode = await workspaceMode();
    final imgHash = await MediaPaths.fileHash(path);
    await db.transaction((txn) async {
      final rows = await txn.query('transactions',
          where: 'id = ?', whereArgs: [id], limit: 1);
      if (rows.isEmpty) throw StateError('العملية غير موجودة.');
      final patch = <String, Object?>{
        'image': MediaPaths.toRelative(path),
        'updated_at': DateTime.now().toIso8601String(),
        'sync_state': mode == 'standalone' ? 'synced' : 'pending',
      };
      final hasAtt = ((rows.first['attachment'] as String?) ?? '').isNotEmpty;
      // لا نطمس تجزئة مرفق أصلي بصورة إيصال مولّدة.
      if (!hasAtt && imgHash.isNotEmpty) patch['attachment_hash'] = imgHash;
      await txn.update('transactions', patch, where: 'id = ?', whereArgs: [id]);
      await (await newRecorder(txn)).record(
        entityType: EntityKind.tx,
        entityId: '$id',
        opType: OpKind.update,
        payload: {
          ...rows.first,
          ...patch,
          '__receipt_image_only': true,
        },
      );
    });
  }

  Future<List<Tx>> transactions({
    int? accountId,
    DateTime? from,
    DateTime? to,
    OpType? type,
    bool includeDeleted = false,
  }) async {
    final db = await _db;
    final ws = requireWorkspaceId;
    final where = <String>["COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?"];
    final args = <Object?>[ws, ws];
    if (!includeDeleted) {
      where.add("COALESCE(deleted_at,'') = ''");
    }
    if (accountId != null) {
      // التحويل يمسّ الحساب عبر from_id/to_id أيضًا.
      where.add('(account_id = ? OR from_id = ? OR to_id = ?)');
      args.addAll([accountId, accountId, accountId]);
    }
    if (from != null) {
      where.add('date >= ?');
      args.add(from.toIso8601String());
    }
    if (to != null) {
      where.add('date <= ?');
      args.add(to.toIso8601String());
    }
    if (type != null) {
      where.add('type = ?');
      args.add(type.code);
    }
    final rows = await db.query(
      'transactions',
      where: where.join(' AND '),
      whereArgs: args,
      orderBy: 'date DESC, id DESC',
    );
    return rows.map(Tx.fromMap).toList();
  }

  static final RegExp _internalTxTagRx = RegExp(
    r'\[(?:#(?:sale_pay|pur_pay)|PURCHASE_PAID|PURCHASE_MODE|ORIG_TX|PAY_CHANNEL|TRANSFER_TO|TRANSFER_RATE):[^\]]+\]',
  );
  static final RegExp _purchasePaidValRx =
      RegExp(r'\[PURCHASE_PAID:\s*([0-9]+(?:\.[0-9]+)?)\s*\]');
  static final RegExp _companionParentRefRx =
      RegExp(r'\[#(?:sale_pay|pur_pay):(\d+)\]');

  static bool hasPositivePurchasePaidTag(String notes) {
    final m = _purchasePaidValRx.firstMatch(notes);
    if (m == null) return false;
    final val = double.tryParse(m.group(1) ?? '') ?? 0.0;
    return val > 0.0001;
  }

  /// يحفظ الوسوم الداخلية النظامية عند تعديل الملاحظات حتى لا تطمسها شاشة التعديل.
  static String preserveInternalTxTags(
    String editedNotes,
    String originalNotes,
  ) {
    final preserved = <String>[];
    for (final m in _internalTxTagRx.allMatches(originalNotes)) {
      final tag = m.group(0);
      if (tag == null || tag.isEmpty) continue;
      if (!editedNotes.contains(tag) && !preserved.contains(tag)) {
        preserved.add(tag);
      }
    }
    if (preserved.isEmpty) return editedNotes;
    final trimmed = editedNotes.trim();
    if (trimmed.isEmpty) return preserved.join('\n');
    return '$trimmed\n${preserved.join('\n')}';
  }

  /// يتحقق مما إذا كانت العملية (فاتورة بيع/شراء أو دفعتها) مرتبطة بدفعة مرافقة.
  Future<bool> hasCompanionPayment(int txId) async {
    final db = await _db;
    final rows = await db.query(
      'transactions',
      where: 'id = ?',
      whereArgs: [txId],
      limit: 1,
    );
    if (rows.isEmpty) return false;
    return _hasCompanionPaymentInExecutor(db, rows.first);
  }

  Future<bool> _hasCompanionPaymentInExecutor(
    DatabaseExecutor ex,
    Map<String, Object?> txRow,
  ) async {
    final id = (txRow['id'] as num?)?.toInt();
    final docKind = '${txRow['doc_kind'] ?? ''}'.trim();
    final notes = '${txRow['notes'] ?? ''}';

    if (docKind == 'sale_payment' || docKind == 'purchase_payment') {
      return true;
    }
    if (docKind == 'purchase' && hasPositivePurchasePaidTag(notes)) {
      return true;
    }
    if (_companionParentRefRx.hasMatch(notes)) {
      return true;
    }
    if (id == null) return false;

    final tagged = await ex.query(
      'transactions',
      columns: const <String>['id'],
      where:
          "id != ? AND COALESCE(deleted_at, '') = '' AND (notes LIKE ? OR notes LIKE ?)",
      whereArgs: [id, '%[#sale_pay:$id]%', '%[#pur_pay:$id]%'],
      limit: 1,
    );
    if (tagged.isNotEmpty) return true;

    final txType = OpType.fromCode('${txRow['type'] ?? ''}');
    final origAccId = (txRow['account_id'] as num?)?.toInt();
    final origCur = '${txRow['currency'] ?? 'YER'}'.trim();
    final origDesc = '${txRow['description'] ?? ''}'.trim();
    final origAmount = ((txRow['amount'] as num?) ?? 0.0).toDouble();
    final origShiftId = (txRow['shift_id'] as num?)?.toInt();
    final origCreatedDt = safeParseNullableDateTime(txRow['created_at']);
    final isPartialSaleInvoice = docKind != 'purchase' &&
        txType == OpType.debit &&
        origAccId != null &&
        origAccId > 0 &&
        origCreatedDt != null &&
        (origDesc.startsWith('فاتورة مبيعات جزئية') ||
            notes.contains('طريقة الدفع: جزئي'));
    if (isPartialSaleInvoice) {
      final legacyCandidates = await ex.query(
        'transactions',
        columns: const <String>['id', 'amount', 'shift_id', 'created_at'],
        where:
            "id != ? AND account_id = ? AND currency = ? AND type = ? "
            "AND COALESCE(deleted_at, '') = '' "
            "AND COALESCE(doc_kind, '') IN ('', 'sale_payment') "
            "AND description LIKE 'دفعة مقدمة من فاتورة مبيعات%' "
            "AND notes NOT LIKE '%[#sale_pay:%'",
        whereArgs: [id, origAccId, origCur, OpType.inflow.code],
      );
      for (final cand in legacyCandidates) {
        final candCreatedDt = safeParseNullableDateTime(cand['created_at']);
        if (candCreatedDt == null) continue;
        final diffMs =
            candCreatedDt.difference(origCreatedDt).inMilliseconds.abs();
        if (diffMs > 5000) continue;
        final candAmt = ((cand['amount'] as num?) ?? 0.0).toDouble();
        if (candAmt <= 0 || candAmt >= origAmount) continue;
        final candShiftId = (cand['shift_id'] as num?)?.toInt();
        if (origShiftId != null &&
            candShiftId != null &&
            candShiftId != origShiftId) {
          continue;
        }
        return true;
      }
    }
    return false;
  }

  /// يحفظ العملية وسطور الفاتورة وحركات خصم المخزون والدفعة المرافقة في معاملة ذرية موحدة.
  /// تمرير [items] (حتى لو كانت فارغة) يستبدل السطور القديمة، أما null فيُبقيها كما هي عند تحديث الصورة.
  Future<int> saveTx(
    Tx tx, {
    List<InvoiceLine>? items,
    bool deductStock = true,
    List<StockMove>? stockMoves,
    Tx? companionTx,
  }) =>
      _saveTxCore(
        tx,
        items: items,
        deductStock: deductStock,
        stockMoves: stockMoves,
        companionTx: companionTx,
        allowCompanionLinkedMutation: false,
      );

  /// مسار مخصص لتحديث الفواتير المرتبطة بدفعات مرافقة بشكل متزامن ومنضبط.
  Future<int> saveCompanionLinkedTx(
    Tx tx, {
    List<InvoiceLine>? items,
    bool deductStock = true,
    List<StockMove>? stockMoves,
    Tx? companionTx,
  }) =>
      _saveTxCore(
        tx,
        items: items,
        deductStock: deductStock,
        stockMoves: stockMoves,
        companionTx: companionTx,
        allowCompanionLinkedMutation: true,
      );

  Future<int> _saveTxCore(
    Tx tx, {
    List<InvoiceLine>? items,
    bool deductStock = true,
    List<StockMove>? stockMoves,
    Tx? companionTx,
    required bool allowCompanionLinkedMutation,
  }) async {
    _ensureNotVisitMode();
    // معرّف الحساب 0 يعني "بدون حساب" (بيع نقدي لعميل عابر). نخزّنه NULL
    // حتى لا يكسر قيد المفتاح الأجنبي (FOREIGN KEY 787).
    final t = (tx.accountId == 0 || tx.fromId == 0 || tx.toId == 0)
        ? tx.copyWith(
            accountId: tx.accountId == 0 ? null : tx.accountId,
            clearAccountId: tx.accountId == 0,
            fromId: tx.fromId == 0 ? null : tx.fromId,
            clearFromId: tx.fromId == 0,
            toId: tx.toId == 0 ? null : tx.toId,
            clearToId: tx.toId == 0,
          )
        : tx;
    if (!t.amount.isFinite || t.amount <= 0) {
      throw StateError('أدخل مبلغًا صحيحًا أكبر من صفر.');
    }
    if (t.currency.trim().isEmpty) throw StateError('اختر العملة.');
    if (t.type == OpType.transfer) {
      if (t.fromId == null || t.toId == null || t.fromId == t.toId) {
        throw StateError('اختر حسابي تحويل مختلفين.');
      }
      if (!t.rate.isFinite || t.rate <= 0) {
        throw StateError('أدخل سعر صرف صحيحًا أكبر من صفر.');
      }
    } else if (t.accountId == null && !_allowsAnonymousAccount(t.type)) {
      if (t.type == OpType.debit) {
        throw StateError('يجب اختيار أو تسجيل حساب عميل لتسجيل المديونية/المتبقي الآجل');
      }
      throw StateError('اختر الحساب.');
    }
    // [R3-C08] منع حفظ عملية غير تحويلية بعملة تخالف عملة الحساب (حتى لا تختفي من رصيده)،
    // والتحقق الصارم من حد الائتمان للعمليات الآجلة اليدوية أيضاً.
    if (t.type != OpType.transfer &&
        t.accountId != null &&
        t.docKind != 'purchase_return') {
      final dbGuard = await _db;
      final accGuardRows = await dbGuard.query(
        'accounts',
        columns: const <String>['name', 'kind', 'currency', 'credit_limit'],
        where: 'id = ?',
        whereArgs: [t.accountId!],
        limit: 1,
      );
      if (accGuardRows.isNotEmpty) {
        final accGuard = accGuardRows.first;
        final accCur = '${accGuard['currency'] ?? ''}'.trim().toUpperCase();
        final txCur = t.currency.trim().toUpperCase();
        final affectsBalance = t.type != OpType.revenue && t.type != OpType.expense;
        if (affectsBalance &&
            accCur.isNotEmpty &&
            txCur.isNotEmpty &&
            accCur != txCur) {
          throw StateError(
            'عملة العملية ($txCur) لا تطابق عملة الحساب «${accGuard['name'] ?? ''}» ($accCur).',
          );
        }
        final accKindStr = '${accGuard['kind'] ?? 'customer'}';
        final creditLimit =
            ((accGuard['credit_limit'] as num?) ?? 0).toDouble();
        if (t.type == OpType.debit &&
            accKindStr != AccountKind.supplier.code &&
            t.docKind != 'purchase' &&
            creditLimit > 0) {
          final accObj = await account(t.accountId!);
          if (accObj != null) {
            final curBal = await balanceOf(accObj);
            var prevSameAccDebit = 0.0;
            if (t.id != null) {
              final prevRows = await dbGuard.query(
                'transactions',
                columns: const <String>['type', 'account_id', 'amount'],
                where: 'id = ?',
                whereArgs: [t.id!],
                limit: 1,
              );
              if (prevRows.isNotEmpty) {
                final pr = prevRows.first;
                if ('${pr['type'] ?? ''}' == OpType.debit.code &&
                    (pr['account_id'] as num?)?.toInt() == t.accountId) {
                  prevSameAccDebit = ((pr['amount'] as num?) ?? 0).toDouble();
                }
              }
            }
            final netDebt = (curBal - prevSameAccDebit) > 0
                ? (curBal - prevSameAccDebit)
                : 0.0;
            if (netDebt + t.amount > creditLimit + 0.0001) {
              throw StateError(
                'لا يمكن حفظ العملية: الرصيد الجديد يتجاوز حد الائتمان المسموح للعميل '
                '«${accObj.name}» (${Fmt.money(creditLimit)} ${accObj.currency}).',
              );
            }
          }
        }
      }
    }
    // التحقق الصارم لمنع الديون المجهولة في البيع الآجل والجزئي،
    // وكذلك حظر البيع الآجل للحسابات الموقوفة مؤقتاً.
    if (t.type == OpType.debit &&
        t.accountId != null &&
        t.docKind != 'purchase' &&
        t.accountKind != AccountKind.supplier) {
      final db = await _db;
      final accRows = await db.query(
        'accounts',
        columns: const <String>[
          'name',
          'kind',
          'is_suspended',
          'suspended_reason',
        ],
        where: 'id = ?',
        whereArgs: [t.accountId!],
        limit: 1,
      );
      final accName =
          accRows.isEmpty ? '' : ('${accRows.first['name'] ?? ''}').trim();
      if (accRows.isEmpty ||
          accName == 'عميل نقدي' ||
          accName == 'عميل نقدي عام') {
        throw StateError(
            'يجب اختيار أو تسجيل حساب عميل لتسجيل المديونية/المتبقي الآجل');
      }
      final accKindStr = '${accRows.first['kind'] ?? 'customer'}';
      final isSuspended =
          ((accRows.first['is_suspended'] as num?)?.toInt() ?? 0) == 1;
      if (isSuspended && accKindStr != AccountKind.supplier.code) {
        var shouldBlock = t.id == null;
        if (!shouldBlock && t.id != null) {
          final prevRows = await db.query(
            'transactions',
            columns: const <String>['type', 'account_id', 'amount'],
            where: 'id = ?',
            whereArgs: [t.id!],
            limit: 1,
          );
          if (prevRows.isEmpty) {
            shouldBlock = true;
          } else {
            final prev = prevRows.first;
            final prevType = '${prev['type'] ?? ''}';
            final prevAccId = prev['account_id'] as int?;
            final prevAmt = ((prev['amount'] as num?) ?? 0).toDouble();
            if (prevType != OpType.debit.code ||
                prevAccId != t.accountId ||
                t.amount > prevAmt + 0.0001) {
              shouldBlock = true;
            }
          }
        }
        if (shouldBlock) {
          throw AccountCreditSuspendedException(
            accountId: t.accountId!,
            accountName: accName,
            reason: '${accRows.first['suspended_reason'] ?? ''}',
          );
        }
      }
    }
    var isSelfEditByMember = false;
    if (t.id == null) {
      await _ensureCan('add_tx').timeout(const Duration(seconds: 4));
    } else {
      _ensureNotVisitMode();
      final hasEditPerm = await can('edit_tx').timeout(
        const Duration(seconds: 3),
        onTimeout: () => false,
      );
      if (!hasEditPerm) {
        final selfEval = await evaluateSelfEditForTx(t.id!);
        if (!selfEval.allowed) {
          throw StateError(selfEval.message);
        }
        isSelfEditByMember = true;
      }
    }
    // [LED-C3] القفل التاريخي: حظر الإنشاء بتاريخ قديم داخل الفترة المقفلة أو تعديل سجل مقفل لغير المدير.
    await _ensureNotAuditLockedDate(t.date);
    if (t.id != null) await _ensureNotAuditLocked(t.id!);
    final db = await _db;
    String mode;
    try {
      mode = await workspaceMode().timeout(
        const Duration(seconds: 2),
        onTimeout: () => 'standalone',
      );
    } catch (_) {
      mode = 'standalone';
    }
    final newSync = mode == 'standalone' ? 'synced' : 'pending';
    // تجزئة SHA-256 للمرفق/صورة الإيصال (إن وجدت) — تُحسب خارج المعاملة
    // لأنها قراءة ملف، وتُخزَّن في attachment_hash لجلب الملف عبر LAN.
    var attHash = '';
    final attSource = t.attachment.isNotEmpty ? t.attachment : t.image;
    if (attSource.isNotEmpty) {
      attHash = await MediaPaths.fileHash(attSource);
    }
    // نخزّن المسارات نسبيةً من جذر documents حتى تبقى صالحة بعد تحديث
    // التطبيق ولا تُسرَّب مسارات مطلقة بلا معنى للأجهزة الأخرى في المزامنة.
    final relAttachment = MediaPaths.toRelative(t.attachment);
    final relImage = MediaPaths.toRelative(t.image);
    final activeOp = await activeShiftOperatorUser();
    late final int id;
    final lowStockAlerts = <({int itemId, String name, double qty, double minQty})>[];
    final reactivatedAccounts = <({int accountId, String accountName})>[];
    final isSaleType = t.docKind != 'purchase' &&
        (t.type == OpType.revenue ||
            t.type == OpType.debit ||
            t.type == OpType.inflow);

    await db.transaction((txn) async {
      final actorId = activeOp?.id ?? await _effectiveActorUserId(executor: txn);
      final rec = SyncRecorder(
        db: txn,
        deviceId: requireDeviceId,
        workspaceId: requireWorkspaceId,
        userId: actorId,
      );
      final nowDt = DateTime.now();
      final now = nowDt.toIso8601String();
      var savedRef = t.reference.trim();

      // تثبيت سعر التكلفة التاريخي على سطور فواتير البيع إن لم يُمرّر مسبقاً.
      Future<List<InvoiceLine>> enrichLinesCost(List<InvoiceLine> src) async {
        if (!isSaleType || src.isEmpty) return src;
        final out = <InvoiceLine>[];
        for (final line in src) {
          if (line.itemId != null && line.costPrice <= 0) {
            final itemRows = await txn.query(
              'items',
              columns: const <String>['buy_price', 'currency'],
              where: 'id = ?',
              whereArgs: [line.itemId!],
              limit: 1,
            );
            if (itemRows.isNotEmpty) {
              final bp = ((itemRows.first['buy_price'] as num?) ?? 0).toDouble();
              final bc = '${itemRows.first['currency'] ?? t.currency}';
              out.add(InvoiceLine(
                id: line.id,
                txId: line.txId,
                itemId: line.itemId,
                name: line.name,
                unit: line.unit,
                quantity: line.quantity,
                unitPrice: line.unitPrice,
                total: line.total,
                costPrice: bp,
                costCurrency: line.costCurrency.isNotEmpty ? line.costCurrency : bc,
                unitFactor: line.normalizedUnitFactor,
              ));
              continue;
            }
          }
          out.add(line);
        }
        return out;
      }

      var effectiveIsSaleType = isSaleType;
      int? effectiveWarehouseId;
      String? extractPayChannel(String notesText) {
        final m = RegExp(r'\[PAY_CHANNEL:([^\]]+)\]').firstMatch(notesText);
        final raw = m?.group(1)?.trim() ?? '';
        return raw.isEmpty ? null : raw;
      }

      if (t.id == null) {
        if (savedRef.isEmpty) {
          savedRef = await _nextSequence(txn, 'counter_tx', table: 'transactions');
        }
        final resolvedShiftId = t.shiftId ??
            await ShiftService.ensureOpenShiftIdInTxn(
              txn,
              workspaceId: requireWorkspaceId,
              deviceId: _deviceId ?? '',
              user: activeOp,
            );
        final resolvedCreatorId = t.createdByUserId ?? actorId;
        final resolvedCashier = t.cashierName.trim().isNotEmpty
            ? t.cashierName.trim()
            : (activeOp?.name ?? '');
        final resolvedDeviceId =
            t.deviceId.trim().isNotEmpty ? t.deviceId.trim() : (_deviceId ?? '');
        effectiveWarehouseId =
            await _normalizeWarehouseIdForWriteInTxn(txn, t.warehouseId);
        var createNotes = t.notes;
        if (!deductStock &&
            stockMoves == null &&
            items != null &&
            items.isNotEmpty &&
            effectiveIsSaleType &&
            !createNotes.contains('[NO_STOCK_DEDUCT]')) {
          createNotes = createNotes.trim().isEmpty
              ? '[NO_STOCK_DEDUCT]'
              : '$createNotes\n[NO_STOCK_DEDUCT]';
        }
        final curRates = await _loadCurrencyRatesInEx(txn);
        final normTxCur = t.currency.trim().toUpperCase();
        final resolvedTxRate = t.type != OpType.transfer
            ? ((t.rate.isFinite && t.rate > 0 && t.rate != 1.0)
                ? t.rate
                : (curRates[normTxCur] ?? 1.0))
            : t.rate;
        final toSave = t.copyWith(
          reference: savedRef,
          rate: resolvedTxRate,
          notes: createNotes,
          syncState: newSync,
          attachmentHash: attHash,
          attachment: relAttachment,
          image: relImage,
          createdByUserId: resolvedCreatorId,
          cashierName: resolvedCashier,
          shiftId: resolvedShiftId,
          deviceId: resolvedDeviceId,
          warehouseId: effectiveWarehouseId,
        );
        final map = toSave.toMap();
        map['workspace_id'] = requireWorkspaceId;
        map['id'] = newGlobalId();
        map['updated_at'] = now;
        id = await txn.insert('transactions', map);
        final resolvedCbId = await _syncCashboxMoveForTxInTxn(
          txn,
          rec,
          txId: id,
          type: toSave.type,
          amount: toSave.amount,
          currency: toSave.currency,
          rate: toSave.rate,
          explicitCashboxId: toSave.cashboxId,
          shiftId: resolvedShiftId,
          date: toSave.date,
          description: toSave.description,
          refKind: toSave.docKind.isNotEmpty ? toSave.docKind : 'tx',
          payChannel: extractPayChannel(toSave.notes),
          actorUserId: actorId,
        );
        final saved = Map<String, Object?>.from(map)..['id'] = id;
        saved['cashbox_id'] = resolvedCbId;
        if (items != null) {
          final enriched = await enrichLinesCost(items);
          await txn.delete(
            'transaction_items',
            where: 'tx_id = ?',
            whereArgs: [id],
          );
          for (final line in enriched) {
            final lm = line.toMap(transactionId: id);
            lm['workspace_id'] = requireWorkspaceId;
            lm['id'] = newGlobalId();
            await txn.insert('transaction_items', lm);
          }
        }
        await rec.record(
          entityType: EntityKind.tx,
          entityId: '$id',
          opType: OpKind.create,
          payload: saved..['items'] = await _lineMaps(txn, id),
        );
      } else {
        id = t.id!;
        final prevRows = await txn.query(
          'transactions',
          where: 'id = ?',
          whereArgs: [id],
          limit: 1,
        );
        final prev = prevRows.isNotEmpty ? prevRows.first : null;
        var effectiveNotes = t.notes;
        if (prev != null && !allowCompanionLinkedMutation) {
          effectiveNotes = preserveInternalTxTags(
            t.notes,
            '${prev['notes'] ?? ''}',
          );
          final isCompanionLinked =
              await _hasCompanionPaymentInExecutor(txn, prev);
          if (isCompanionLinked) {
            final prevAmt = ((prev['amount'] as num?) ?? 0.0).toDouble();
            final prevCur = '${prev['currency'] ?? ''}'.trim().toUpperCase();
            final prevAccRaw = (prev['account_id'] as num?)?.toInt();
            final prevAcc =
                (prevAccRaw != null && prevAccRaw > 0) ? prevAccRaw : null;
            final nextAcc =
                (t.accountId != null && t.accountId! > 0) ? t.accountId : null;
            final prevFromRaw = (prev['from_id'] as num?)?.toInt();
            final prevFrom =
                (prevFromRaw != null && prevFromRaw > 0) ? prevFromRaw : null;
            final nextFrom =
                (t.fromId != null && t.fromId! > 0) ? t.fromId : null;
            final prevToRaw = (prev['to_id'] as num?)?.toInt();
            final prevTo =
                (prevToRaw != null && prevToRaw > 0) ? prevToRaw : null;
            final nextTo = (t.toId != null && t.toId! > 0) ? t.toId : null;
            final prevType = OpType.fromCode('${prev['type'] ?? ''}');
            if (!Fmt.sameMoney(t.amount, prevAmt) ||
                t.currency.trim().toUpperCase() != prevCur ||
                nextAcc != prevAcc ||
                nextFrom != prevFrom ||
                nextTo != prevTo ||
                t.type != prevType) {
              throw StateError(
                'هذه الفاتورة مرتبطة بدفعة مرافقة؛ لا يمكن تعديل المبلغ الإجمالي '
                'أو العملة أو الحساب أو نوع العملية بشكل منفرد. '
                'يمكنك تعديل الوصف أو الملاحظات فقط.',
              );
            }
          }
        }
        final prevDocKind = '${prev?['doc_kind'] ?? ''}'.trim();
        final prevOrigTxId = '${prev?['original_tx_id'] ?? ''}'.trim();
        final prevShiftId = (prev?['shift_id'] as num?)?.toInt();
        final prevCategory = '${prev?['category'] ?? ''}'.trim();
        final prevAttachment = '${prev?['attachment'] ?? ''}'.trim();
        final prevAttHash = '${prev?['attachment_hash'] ?? ''}'.trim();
        final prevCreatorId = (prev?['created_by_user_id'] as num?)?.toInt();
        final prevCashier = '${prev?['cashier_name'] ?? ''}'.trim();

        final effectiveDocKind =
            t.docKind.trim().isNotEmpty ? t.docKind.trim() : prevDocKind;
        final effectiveOrigTxId =
            (t.originalTxId != null && t.originalTxId!.trim().isNotEmpty)
                ? t.originalTxId!.trim()
                : (prevOrigTxId.isNotEmpty ? prevOrigTxId : null);
        final effectiveShiftId = t.shiftId ?? prevShiftId;
        final effectiveCategory =
            t.category.trim().isNotEmpty ? t.category.trim() : prevCategory;
        final effectiveAttachment =
            relAttachment.isNotEmpty ? relAttachment : prevAttachment;
        final effectiveAttHash = attHash.isNotEmpty ? attHash : prevAttHash;
        final effectiveCreatorId = isSelfEditByMember ? (prevCreatorId ?? t.createdByUserId) : (t.createdByUserId ?? prevCreatorId);
        final effectiveCashier =
            t.cashierName.trim().isNotEmpty ? t.cashierName.trim() : prevCashier;
        final prevDeviceId = '${prev?['device_id'] ?? ''}'.trim();
        final effectiveDeviceId = t.deviceId.trim().isNotEmpty
            ? t.deviceId.trim()
            : (prevDeviceId.isNotEmpty ? prevDeviceId : (_deviceId ?? ''));
        final prevCashboxId = (prev?['cashbox_id'] as num?)?.toInt();
        final prevWarehouseId = (prev?['warehouse_id'] as num?)?.toInt();
        final prevExpCatId = (prev?['expense_category_id'] as num?)?.toInt();
        final prevOpType = prev != null
            ? OpType.fromCode('${prev['type'] ?? ''}')
            : t.type;
        final prevIsSaleType = prev != null &&
            prevDocKind != 'purchase' &&
            prevDocKind != 'purchase_payment' &&
            prevDocKind != 'purchase_return' &&
            prevDocKind != 'sale_payment' &&
            prevDocKind != 'sale_return' &&
            prevOrigTxId.isEmpty &&
            (prevOpType == OpType.revenue ||
                prevOpType == OpType.debit ||
                prevOpType == OpType.inflow);
        final effectiveCashboxId = t.cashboxId ?? prevCashboxId;
        effectiveWarehouseId = await _normalizeWarehouseIdForWriteInTxn(
          txn,
          t.warehouseId ?? prevWarehouseId,
        );
        final effectiveExpCatId = t.expenseCategoryId ?? prevExpCatId;

        effectiveIsSaleType = effectiveDocKind != 'purchase' &&
            effectiveDocKind != 'purchase_payment' &&
            effectiveDocKind != 'purchase_return' &&
            effectiveDocKind != 'sale_payment' &&
            effectiveDocKind != 'sale_return' &&
            effectiveDocKind != 'sale_return_credit' &&
            (effectiveOrigTxId == null || effectiveOrigTxId.isEmpty) &&
            (t.type == OpType.revenue ||
                t.type == OpType.debit ||
                t.type == OpType.inflow);

        // التحقق من سقف المرتجعات عند تعديل سند مرتجع مرتبط بفاتورة أصلية
        if (effectiveOrigTxId != null && effectiveOrigTxId.isNotEmpty) {
          final origNumId = int.tryParse(effectiveOrigTxId);
          if (origNumId != null) {
            final origRows = await txn.query(
              'transactions',
              columns: const <String>['amount'],
              where: 'id = ?',
              whereArgs: [origNumId],
              limit: 1,
            );
            if (origRows.isNotEmpty) {
              final origAmt =
                  ((origRows.first['amount'] as num?) ?? 0).toDouble();
              final otherRetRows = await txn.query(
                'transactions',
                columns: const <String>['amount'],
                where:
                    "id != ? AND (deleted_at IS NULL OR deleted_at = '') AND COALESCE(doc_kind, '') != 'sale_payment' AND (original_tx_id = ? OR notes LIKE ?)",
                whereArgs: [id, effectiveOrigTxId, '%[ORIG_TX:$effectiveOrigTxId]%'],
              );
              final otherRetSum = otherRetRows.fold<double>(
                0.0,
                (s, r) => s + (((r['amount'] as num?) ?? 0).toDouble()),
              );
              if (origAmt > 0 && (otherRetSum + t.amount) > origAmt + 0.01) {
                throw StateError(
                  'مبلغ المرتجع يتجاوز صافي الفاتورة الأصلية المتاح للاسترداد.',
                );
              }
            }
          }
        }

        final isProtectedDoc = effectiveDocKind == 'purchase' ||
            effectiveDocKind == 'purchase_payment' ||
            effectiveDocKind == 'purchase_return' ||
            effectiveDocKind == 'sale_payment' ||
            effectiveDocKind == 'sale_return' ||
            effectiveDocKind == 'sale_return_credit' ||
            (effectiveOrigTxId != null && effectiveOrigTxId.isNotEmpty);
        final allowItemsMutation =
            items != null && !(items.isEmpty && isProtectedDoc);

        // [C3] إعادة كميات السطور القديمة إلى المخزن السابق حصراً عند استبدال سطور فاتورة بيع
        // حتى لو تغيّر نوع العملية من بيع إلى غير بيع أو تغيّر المخزن أثناء التعديل.
        if (allowItemsMutation && deductStock && prevIsSaleType) {
          // [R3-C05] حذف ناعم لحركات البيع القديمة الموسومة بـ [#sale:$id]
          // بدلاً من إبقائها نشطة مع حركة رجوع مؤقتة (منعاً لتضخم المخزون عند deleteTx).
          final prevSaleMoves = await txn.query(
            'stock_moves',
            where:
                "kind = 'sale' AND (deleted_at IS NULL OR deleted_at = '') AND notes LIKE ?",
            whereArgs: ['%[#sale:$id]%'],
          );
          if (prevSaleMoves.isNotEmpty) {
            for (final mv in prevSaleMoves) {
              await _deleteStockMoveRowInTxn(txn, rec, mv);
            }
          } else {
            final restoreWhId =
                prevWarehouseId ?? await _resolveDefaultWarehouseIdInTxn(txn);
            final oldRows = await _lineMaps(txn, id);
            final prevNotes = '${prev['notes'] ?? ''}';
            if (!prevNotes.contains('[NO_STOCK_DEDUCT]')) {
              for (final oldMap in oldRows) {
                final oldLine = InvoiceLine.fromMap(oldMap);
                if (oldLine.itemId != null && oldLine.quantity > 0) {
                  await _applyStockMoveInTxn(
                    txn,
                    rec,
                    StockMove(
                      itemId: oldLine.itemId!,
                      quantity: oldLine.baseQuantity,
                      kind: StockKind.ret,
                      unitPrice: oldLine.normalizedUnitFactor > 1
                          ? oldLine.unitPrice / oldLine.normalizedUnitFactor
                          : oldLine.unitPrice,
                      warehouseId: restoreWhId,
                      date: nowDt,
                      createdAt: nowDt,
                      notes: 'تعديل سطور فاتورة #$id',
                    ),
                  );
                }
              }
            }
          }
        }
        final toSave = t.copyWith(
          syncState: newSync,
          notes: effectiveNotes,
          category: effectiveCategory,
          attachmentHash: effectiveAttHash,
          attachment: effectiveAttachment,
          image: relImage,
          createdByUserId: effectiveCreatorId,
          cashierName: effectiveCashier,
          originalTxId: effectiveOrigTxId,
          shiftId: effectiveShiftId,
          docKind: effectiveDocKind,
          deviceId: effectiveDeviceId,
          cashboxId: effectiveCashboxId,
          warehouseId: effectiveWarehouseId,
          expenseCategoryId: effectiveExpCatId,
        );
        final map = toSave.toMap();
        map['workspace_id'] = requireWorkspaceId;
        map.remove('id');
        // منع إعادة تصفير وقت الإنشاء الأصلي عند أي تعديل لحماية مهلة التعديل الذاتي.
        map.remove('created_at');
        map['updated_at'] = now;
        await txn.update('transactions', map, where: 'id = ?', whereArgs: [id]);
        if (isSelfEditByMember) {
          final oldAmt = ((prev?['amount'] as num?) ?? 0).toDouble();
          await logActivityTx(
            txn,
            'تعديل ذاتي لعملية #$id ضمن المهلة ($oldAmt ← ${toSave.amount} ${toSave.currency})',
            'tx',
            '$id',
          );
        }
        final resolvedCbId = await _syncCashboxMoveForTxInTxn(
          txn,
          rec,
          txId: id,
          type: toSave.type,
          amount: toSave.amount,
          currency: toSave.currency,
          rate: toSave.rate,
          explicitCashboxId: effectiveCashboxId,
          shiftId: effectiveShiftId,
          date: toSave.date,
          description: toSave.description,
          refKind: effectiveDocKind.isNotEmpty ? effectiveDocKind : 'tx',
          payChannel: extractPayChannel(toSave.notes),
          actorUserId: actorId,
        );
        if (allowItemsMutation) {
          final enriched = await enrichLinesCost(items);
          await txn.delete(
            'transaction_items',
            where: 'tx_id = ?',
            whereArgs: [id],
          );
          for (final line in enriched) {
            final lm = line.toMap(transactionId: id);
            lm['workspace_id'] = requireWorkspaceId;
            lm['id'] = newGlobalId();
            await txn.insert('transaction_items', lm);
          }
        }
        final saved = Map<String, Object?>.from(map)..['id'] = id;
        // [H3] عكس تصفير الصندوق (null) في حمولة المزامنة عند تحول العملية إلى آجلة
        saved['cashbox_id'] = resolvedCbId;
        await rec.record(
          entityType: EntityKind.tx,
          entityId: '$id',
          opType: OpKind.update,
          payload: saved..['items'] = await _lineMaps(txn, id),
        );
      }

      // حفظ العملية المرافقة (مثل الدفعة المقدمة في البيع الجزئي) داخل نفس المعاملة الذرية
      // مع فارق زمني رتيب (+1ms) لضمان عدم تطابق الطابع الزمني وترتيب الرفع الحتمي.
      if (companionTx != null && companionTx.amount > 0) {
        final compNowDt = nowDt.add(const Duration(milliseconds: 1));
        final compNow = compNowDt.toIso8601String();
        var compRef = companionTx.reference.trim();
        if (compRef.isEmpty) {
          compRef = await _nextSequence(txn, 'counter_tx', table: 'transactions');
        }
        final compShiftId = companionTx.shiftId ??
            await ShiftService.ensureOpenShiftIdInTxn(
              txn,
              workspaceId: requireWorkspaceId,
              deviceId: _deviceId ?? '',
              user: activeOp,
            );
        final rawCompDocKind = companionTx.docKind.trim();
        final compDocKind = rawCompDocKind.isNotEmpty
            ? rawCompDocKind
            : (effectiveIsSaleType && companionTx.type == OpType.inflow
                ? 'sale_payment'
                : '');
        var compNotes = companionTx.notes.trim();
        if (compDocKind == 'sale_payment') {
          final marker = '[#sale_pay:$id]';
          if (!compNotes.contains(marker)) {
            compNotes = compNotes.isEmpty ? marker : '$compNotes\n$marker';
          }
        }
        final compNormCur = companionTx.currency.trim().toUpperCase();
        final curRates = await _loadCurrencyRatesInEx(txn);
        final resolvedCompRate = companionTx.type != OpType.transfer
            ? ((companionTx.rate.isFinite &&
                    companionTx.rate > 0 &&
                    companionTx.rate != 1.0)
                ? companionTx.rate
                : (curRates[compNormCur] ?? 1.0))
            : companionTx.rate;
        final compToSave = companionTx.copyWith(
          reference: compRef,
          rate: resolvedCompRate,
          notes: compNotes,
          docKind: compDocKind,
          syncState: newSync,
          createdByUserId: companionTx.createdByUserId ?? actorId,
          cashierName: companionTx.cashierName.trim().isNotEmpty
              ? companionTx.cashierName.trim()
              : (activeOp?.name ?? ''),
          shiftId: compShiftId,
          deviceId: companionTx.deviceId.trim().isNotEmpty
              ? companionTx.deviceId.trim()
              : (_deviceId ?? ''),
          cashboxId: companionTx.cashboxId ?? t.cashboxId,
        );
        final compMap = compToSave.toMap();
        compMap['workspace_id'] = requireWorkspaceId;
        compMap['id'] = newGlobalId();
        compMap['created_at'] = compNow;
        compMap['updated_at'] = compNow;
        final compId = await txn.insert('transactions', compMap);
        final compCbId = await _syncCashboxMoveForTxInTxn(
          txn,
          rec,
          txId: compId,
          type: compToSave.type,
          amount: compToSave.amount,
          currency: compToSave.currency,
          rate: compToSave.rate,
          explicitCashboxId: compToSave.cashboxId,
          shiftId: compShiftId,
          date: compToSave.date,
          description: compToSave.description,
          refKind: compDocKind.isNotEmpty ? compDocKind : 'tx',
          actorUserId: actorId,
        );
        final compSaved = Map<String, Object?>.from(compMap)..['id'] = compId;
        if (compCbId != null) compSaved['cashbox_id'] = compCbId;
        await rec.record(
          entityType: EntityKind.tx,
          entityId: '$compId',
          opType: OpKind.create,
          payload: compSaved..['items'] = const <Map<String, Object?>>[],
          explicitTime: compNowDt,
        );
        await logActivityTx(
          txn,
          '${compToSave.type.label}: ${compToSave.amount}',
          'tx',
          '$compId',
        );
      }

      // [C3] + [C4] خصم المخزون ذرياً من effectiveWarehouseId بالوحدة الأساسية الصغرى
      // مع وسم حركات المبيعات بـ [#sale:$id] لضمان العكس الدقيق عند الحذف أو التعديل.
      final txWhForMoves =
          effectiveWarehouseId ?? await _resolveDefaultWarehouseIdInTxn(txn);
      final effectiveMoves = stockMoves ??
          ((deductStock && items != null && items.isNotEmpty && effectiveIsSaleType)
              ? [
                  for (final line in items)
                    if (line.itemId != null && line.quantity > 0)
                      StockMove(
                        itemId: line.itemId!,
                        quantity: line.baseQuantity,
                        kind: StockKind.sale,
                        unitPrice: line.normalizedUnitFactor > 1
                            ? line.unitPrice / line.normalizedUnitFactor
                            : line.unitPrice,
                        warehouseId: txWhForMoves,
                        date: t.date,
                        createdAt: nowDt,
                        notes: line.normalizedUnitFactor > 1
                            ? 'مبيع فاتورة #${savedRef.isEmpty ? id : savedRef} (${Fmt.qty(line.quantity)} ${line.unit} × ${Fmt.qty(line.normalizedUnitFactor)}) [#sale:$id]'
                            : 'مبيع فاتورة #${savedRef.isEmpty ? id : savedRef} [#sale:$id]',
                      ),
                ]
              : const <StockMove>[]);

      for (final m in effectiveMoves) {
        final res = await _applyStockMoveInTxn(txn, rec, m);
        if (res.lowStock != null) {
          lowStockAlerts.add(res.lowStock!);
        }
      }

      // فحص التفعيل التلقائي للبيع الآجل عند سداد الرصيد بالكامل.
      final touchedAccounts = <int>{
        if (t.accountId != null && t.accountId! > 0) t.accountId!,
        if (t.fromId != null && t.fromId! > 0) t.fromId!,
        if (companionTx?.accountId != null && companionTx!.accountId! > 0)
          companionTx.accountId!,
      };
      for (final accId in touchedAccounts) {
        final reactivated =
            await _autoReactivateCreditIfSettledInTxn(txn, rec, accId, now);
        if (reactivated != null) {
          reactivatedAccounts.add(reactivated);
        }
      }

      await logActivityTx(
        txn,
        t.id == null ? '${t.type.label}: ${t.amount}' : 'تعديل عملية',
        'tx',
        '$id',
      );
    });

    for (final alert in lowStockAlerts) {
      await notify(
        title: 'مخزون منخفض: ${alert.name}',
        body: 'الكمية المتبقية ${alert.qty.toStringAsFixed(0)} '
            'وصلت حد التنبيه ${alert.minQty.toStringAsFixed(0)}',
        kind: 'warning',
        entityType: 'item',
        entityId: '${alert.itemId}',
      );
    }
    for (final ra in reactivatedAccounts) {
      await notify(
        title: 'تم إعادة تفعيل البيع الآجل تلقائياً: ${ra.accountName}',
        body: 'تم سداد رصيد العميل بالكامل وأصبح البيع الآجل متاحاً تلقائياً.',
        kind: 'info',
        entityType: 'account',
        entityId: '${ra.accountId}',
      );
    }
    return id;
  }

  /// سطور الفاتورة بصيغة خرائط لإرفاقها في حمولة المزامنة.
  Future<List<Map<String, Object?>>> _lineMaps(
      DatabaseExecutor txn, int txId) async {
    final rows = await txn.query('transaction_items',
        where: 'tx_id = ?', whereArgs: [txId], orderBy: 'id ASC');
    return rows.map(Map<String, Object?>.from).toList();
  }

  /// العمليات النقدية (إيراد/مصروف/قبض/صرف) يمكن حفظها بدون حساب مرتبط،
  /// مثل بيع نقدي لعميل عابر في نقطة البيع.
  static bool _allowsAnonymousAccount(OpType type) =>
      type == OpType.revenue ||
      type == OpType.expense ||
      type == OpType.inflow ||
      type == OpType.outflow;

  /// تفاصيل الأصناف المرتبطة بعملية مالية.
  Future<List<InvoiceLine>> transactionItems(int txId) async {
    final db = await _db;
    final rows = await db.query(
      'transaction_items',
      where: 'tx_id = ?',
      whereArgs: [txId],
      orderBy: 'id ASC',
    );
    return rows.map(InvoiceLine.fromMap).toList();
  }

  /// معرّفات العمليات التي تمثل فواتير مبيعات فعلية مرتبطة بأصناف في transaction_items.
  Future<Set<int>> posInvoiceTxIds() async {
    final db = await _db;
    final rows = await db.rawQuery(
      'SELECT DISTINCT tx_id FROM transaction_items WHERE tx_id IS NOT NULL',
    );
    final ids = <int>{};
    for (final r in rows) {
      final id = (r['tx_id'] as num?)?.toInt();
      if (id != null && id > 0) ids.add(id);
    }
    return ids;
  }

  /// عدد العمليات المحلية غير المتزامنة في طابور المزامنة (sync_queue).
  Future<int> pendingSyncOperationsCount() async {
    try {
      final db = await _db;
      final rows = await db.rawQuery(
        "SELECT COUNT(*) AS c FROM sync_queue WHERE status IS NULL OR status != 'done'",
      );
      if (rows.isEmpty) return 0;
      return (rows.first['c'] as num?)?.toInt() ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// ملخص المبيعات الفعلية لفواتير نقطة البيع فقط (نقدية + آجلة - مرتجعات) ضمن نطاق زمني محدد
  /// مع دعم الفلاتر المتعددة (القسم، الفئة، الصنف، الجهاز، الموظف، طريقة الدفع، نوع الفاتورة، العملة)
  /// والمخطط الزمني والنسب المئوية. محمي بصلاحية `can_view_sales_summary`.
  Future<Map<String, dynamic>> posSalesSummary({
    DateTime? from,
    DateTime? to,
    int? sectionId,
    int? categoryId,
    int? itemId,
    String? deviceId,
    int? userId,
    String? paymentKind, // 'all' | 'cash' | 'credit'
    String? invoiceType, // 'all' | 'sale' | 'return'
    String? currency,
  }) async {
    final allowed = await can('can_view_sales_summary') ||
        (await effectivePermissions()).canViewSalesSummary;
    if (!allowed) {
      return const {
        'allowed': false,
        'isOwner': false,
        'invoiceCount': 0,
        'returnCount': 0,
        'grossByCurrency': <String, double>{},
        'returnsByCurrency': <String, double>{},
        'netByCurrency': <String, double>{},
        'cashByCurrency': <String, double>{},
        'creditByCurrency': <String, double>{},
        'timeline': <Map<String, Object?>>[],
        'bySection': <Map<String, Object?>>[],
        'byCategory': <Map<String, Object?>>[],
        'byItem': <Map<String, Object?>>[],
        'byDevice': <Map<String, Object?>>[],
        'byUser': <Map<String, Object?>>[],
        'invoices': <Map<String, Object?>>[],
      };
    }
    final scope = await totalsScopeContext();
    final isOwner = await isWorkspaceOwner();
    final isManagerTotals = scope.isManagerScope;
    final db = await _db;
    final whereParts = <String>[
      "(t.deleted_at IS NULL OR t.deleted_at = '')",
      "COALESCE(t.doc_kind, '') NOT IN ('purchase', 'purchase_payment', 'purchase_return', 'sale_payment')",
      "t.description NOT LIKE 'دفعة مقدمة من فاتورة%'",
      "("
          "EXISTS (SELECT 1 FROM transaction_items ti WHERE ti.tx_id = t.id) OR "
          "t.description LIKE 'فاتورة نقدية مدفوعة%' OR "
          "t.description LIKE 'فاتورة مبيعات%' OR "
          "t.description LIKE 'مرتجع %' OR "
          "t.category = 'مرتجع مبيعات' OR "
          "COALESCE(t.original_tx_id, '') != '' OR "
          "t.notes LIKE '%[ORIG_TX:%'"
          ")",
    ];
    final args = <Object?>[];
    if (from != null) {
      final dFrom =
          '${from.year.toString().padLeft(4, '0')}-${from.month.toString().padLeft(2, '0')}-${from.day.toString().padLeft(2, '0')}';
      whereParts.add('substr(t.date, 1, 10) >= ?');
      args.add(dFrom);
    }
    if (to != null) {
      final dTo =
          '${to.year.toString().padLeft(4, '0')}-${to.month.toString().padLeft(2, '0')}-${to.day.toString().padLeft(2, '0')}';
      whereParts.add('substr(t.date, 1, 10) <= ?');
      args.add(dTo);
    }
    final posSummaryWs = requireWorkspaceId;
    whereParts.add("COALESCE(NULLIF(TRIM(t.workspace_id), ''), ?) = ?");
    args.addAll([posSummaryWs, posSummaryWs]);
    final rows = await db.rawQuery(
      "SELECT t.* FROM transactions t WHERE ${whereParts.join(' AND ')} ORDER BY t.date DESC, t.id DESC",
      args,
    );

    final curRates = <String, double>{
      for (final c in kDefaultCurrencies)
        c.code.trim().toUpperCase():
            (c.rate.isFinite && c.rate > 0) ? c.rate : 1.0,
    };
    try {
      final curRows = await db.query(
        'currencies',
        columns: const ['code', 'rate'],
        where: 'workspace_id = ?',
        whereArgs: [requireWorkspaceId],
      );
      for (final cr in curRows) {
        final code = '${cr['code'] ?? ''}'.trim().toUpperCase();
        final rate = (cr['rate'] as num?)?.toDouble() ?? 1.0;
        if (code.isNotEmpty && rate.isFinite && rate > 0) {
          curRates[code] = rate;
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L3600', e, stackTrace: st);
    }
    var defCurrencyCode = 'YER';
    try {
      final stRows = await db.query(
        'settings',
        columns: const ['value'],
        where: "key = 'defaultCurrency'",
        limit: 1,
      );
      if (stRows.isNotEmpty) {
        final v = '${stRows.first['value'] ?? ''}'.trim();
        if (v.isNotEmpty) defCurrencyCode = v.toUpperCase();
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L3613', e, stackTrace: st);
    }
    double convertAmt(double amt, String fromCur, String toCur) {
      final f = fromCur.trim().toUpperCase();
      final to = toCur.trim().toUpperCase();
      if (f.isEmpty || to.isEmpty || f == to) return amt;
      final rf = curRates[f];
      final rt = curRates[to];
      if (rf == null || rt == null || rf <= 0 || rt <= 0) return amt;
      return (amt * rf) / rt;
    }

    // جلب بيانات الفهرسة المساعدة (الأقسام، الفئات، الأصناف، الأجهزة، المستخدمين، وبنود الفواتير)
    final secRows = await db.query('sections');
    final sectionNames = <int, String>{
      for (final r in secRows)
        if (r['id'] is int) r['id'] as int: '${r['name'] ?? 'عام'}',
    };
    final catRows = await db.query('item_categories',
        where: "COALESCE(deleted_at,'') = ''");
    final categoryNames = <int, String>{
      for (final r in catRows)
        if (r['id'] is int) r['id'] as int: '${r['name'] ?? 'عام'}',
    };
    final categorySection = <int, int?>{
      for (final r in catRows)
        if (r['id'] is int) r['id'] as int: r['section_id'] as int?,
    };
    final itemRows =
        await db.query('items', where: "COALESCE(deleted_at,'') = ''");
    final itemMeta = <int, Map<String, Object?>>{
      for (final r in itemRows)
        if (r['id'] is int) r['id'] as int: r,
    };
    final devRows = await db.query('devices',
        where: "COALESCE(revoked_at,'') = '' AND COALESCE(expelled_at,'') = ''");
    final deviceNames = <String, String>{
      for (final r in devRows)
        '${r['id'] ?? ''}': '${r['name'] ?? r['id'] ?? 'جهاز'}',
    };
    final usrRows =
        await db.query('users', where: "COALESCE(deleted_at,'') = ''");
    final userNames = <int, String>{
      for (final r in usrRows)
        if (r['id'] is int) r['id'] as int: '${r['name'] ?? 'موظف'}',
    };
    final accRows = await db.query('accounts');
    final accountNames = <int, String>{
      for (final r in accRows)
        if (r['id'] is int) r['id'] as int: '${r['name'] ?? ''}',
    };

    final txIds = rows.map((r) => r['id']).whereType<int>().toList();
    final linesByTx = <int, List<Map<String, Object?>>>{};
    final opMetaByTx = <int, ({String deviceId, int? userId})>{};
    if (txIds.isNotEmpty) {
      const chunkSize = 450;
      for (var i = 0; i < txIds.length; i += chunkSize) {
        final end =
            (i + chunkSize < txIds.length) ? i + chunkSize : txIds.length;
        final chunk = txIds.sublist(i, end);
        final ph = List.filled(chunk.length, '?').join(',');
        final chunkLines = await db.query(
          'transaction_items',
          where: 'tx_id IN ($ph)',
          whereArgs: chunk,
        );
        for (final l in chunkLines) {
          final tid = l['tx_id'] as int?;
          if (tid != null) {
            (linesByTx[tid] ??= <Map<String, Object?>>[]).add(l);
          }
        }
      }
      final needOpIds = <String>[
        for (final r in rows)
          if (r['id'] is int &&
              ('${r['device_id'] ?? ''}'.trim().isEmpty ||
                  r['created_by_user_id'] == null))
            '${r['id']}',
      ];
      if (needOpIds.isNotEmpty) {
        try {
          for (var i = 0; i < needOpIds.length; i += chunkSize) {
            final end = (i + chunkSize < needOpIds.length)
                ? i + chunkSize
                : needOpIds.length;
            final chunk = needOpIds.sublist(i, end);
            final ph = List.filled(chunk.length, '?').join(',');
            final txOpRows = await db.query(
              'operations',
              columns: ['entity_id', 'device_id', 'user_id'],
              where:
                  "entity_type = 'tx' AND op_type = 'create' AND entity_id IN ($ph)",
              whereArgs: chunk,
            );
            for (final opRow in txOpRows) {
              final tid = int.tryParse('${opRow['entity_id'] ?? ''}');
              if (tid != null && !opMetaByTx.containsKey(tid)) {
                opMetaByTx[tid] = (
                  deviceId: '${opRow['device_id'] ?? ''}',
                  userId: opRow['user_id'] as int?,
                );
              }
            }
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L3718', e, stackTrace: st);
        }
      }
    }

    var invoiceCount = 0;
    var returnCount = 0;
    final costByCur = <String, double>{};
    final grossByCur = <String, double>{};
    final returnsByCur = <String, double>{};
    final netByCur = <String, double>{};
    final cashByCur = <String, double>{};
    final creditByCur = <String, double>{};
    final profitByCur = <String, double>{};
    final allCurrencies = <String>{};

    final singleDay = from != null &&
        to != null &&
        from.year == to.year &&
        from.month == to.month &&
        from.day == to.day;
    final timelineMap =
        <String, ({double sales, double returns, double profit, int count, int retCount})>{};
    final sectionTotals = <int?, ({String name, double amount, int count})>{};
    final categoryTotals = <int?, ({String name, double amount, int count})>{};
    final itemTotals =
        <int?, ({String name, double amount, double qty, int count})>{};
    final deviceTotals = <String, ({String name, double amount, int count})>{};
    final userTotals = <int?, ({String name, double amount, int count})>{};
    final filteredInvoices = <Map<String, Object?>>[];

    final filterPay = (paymentKind ?? 'all').trim();
    final filterType = (invoiceType ?? 'all').trim();
    final filterCur = (currency ?? '').trim();
    final filterDev = (deviceId ?? '').trim();

    for (final r in rows) {
      final t = Tx.fromMap(r);
      if (t.docKind == 'purchase' ||
          t.docKind == 'purchase_payment' ||
          t.docKind == 'purchase_return' ||
          t.docKind == 'sale_payment') {
        continue;
      }
      final desc = t.description.trim();
      final isRet = desc.startsWith('مرتجع ') ||
          t.category == 'مرتجع مبيعات' ||
          (t.originalTxId ?? '').trim().isNotEmpty ||
          t.notes.contains('[ORIG_TX:');
      final isSale = !isRet &&
          (t.type == OpType.revenue ||
              (t.type == OpType.debit &&
                  t.accountKind != AccountKind.supplier));
      if (!isRet && !isSale) continue;

      allCurrencies.add(t.currency);
      if (filterCur.isNotEmpty && filterCur != 'all' && t.currency != filterCur) {
        continue;
      }
      final isCash =
          t.type == OpType.revenue || t.type == OpType.outflow || t.accountId == null;
      if (filterPay == 'cash' && !isCash) continue;
      if (filterPay == 'credit' && isCash) continue;
      if (filterType == 'sale' && isRet) continue;
      if (filterType == 'return' && !isRet) continue;

      final tid = t.id ?? 0;
      final opInfo = opMetaByTx[tid];
      if (!isManagerTotals &&
          !txBelongsToTotalsScope(
            t,
            isManagerScope: false,
            deviceId: scope.deviceId,
            userId: scope.userId,
            opDeviceByTxId: {
              for (final e in opMetaByTx.entries)
                if (e.value.deviceId.trim().isNotEmpty) e.key: e.value.deviceId,
            },
          )) {
        continue;
      }
      final txDevId = t.deviceId.trim().isNotEmpty
          ? t.deviceId.trim()
          : (opInfo?.deviceId.trim() ?? '');
      final txUserId = t.createdByUserId ?? opInfo?.userId;
      if (filterDev.isNotEmpty && filterDev != 'all' && txDevId != filterDev) {
        continue;
      }
      if (userId != null && txUserId != userId) {
        continue;
      }

      final txLines = linesByTx[tid] ?? const <Map<String, Object?>>[];
      double effectiveAmount = t.amount;
      final matchedLines = <Map<String, Object?>>[];

      if (sectionId != null || categoryId != null || itemId != null) {
        if (txLines.isEmpty) continue;
        double matchedSum = 0;
        for (final l in txLines) {
          final lid = l['item_id'] as int?;
          final im = lid != null ? itemMeta[lid] : null;
          final lCatId = im?['category_id'] as int?;
          final lSecId =
              (im?['section_id'] as int?) ?? (lCatId != null ? categorySection[lCatId] : null);
          if (itemId != null && lid != itemId) continue;
          if (categoryId != null && lCatId != categoryId) continue;
          if (sectionId != null && lSecId != sectionId) continue;
          matchedLines.add(l);
          final lineTotal = ((l['total'] as num?) ??
                  (((l['quantity'] as num?) ?? 1) *
                      ((l['unit_price'] as num?) ?? 0)))
              .toDouble();
          matchedSum += lineTotal;
        }
        if (matchedLines.isEmpty) continue;
        effectiveAmount = matchedSum > 0 ? matchedSum : t.amount;
      } else {
        matchedLines.addAll(txLines);
      }

      if (isRet) {
        returnCount++;
        returnsByCur[t.currency] =
            (returnsByCur[t.currency] ?? 0) + effectiveAmount;
        netByCur[t.currency] = (netByCur[t.currency] ?? 0) - effectiveAmount;
      } else {
        invoiceCount++;
        grossByCur[t.currency] =
            (grossByCur[t.currency] ?? 0) + effectiveAmount;
        netByCur[t.currency] = (netByCur[t.currency] ?? 0) + effectiveAmount;
        if (isCash) {
          cashByCur[t.currency] =
              (cashByCur[t.currency] ?? 0) + effectiveAmount;
        } else {
          creditByCur[t.currency] =
              (creditByCur[t.currency] ?? 0) + effectiveAmount;
        }
      }

      double txProfitDelta = 0.0;
      if (isOwner && matchedLines.isNotEmpty) {
        var totalRawLineRev = 0.0;
        var eligibleRawRev = 0.0;
        var matchedCost = 0.0;
        for (final l in txLines) {
          final qty = ((l['quantity'] as num?) ?? 1).toDouble();
          final lineTotal = ((l['total'] as num?) ??
                  (qty * ((l['unit_price'] as num?) ?? 0)))
              .toDouble();
          totalRawLineRev += lineTotal;
        }
        for (final l in matchedLines) {
          final lid = l['item_id'] as int?;
          final im = lid != null ? itemMeta[lid] : null;
          final qty = ((l['quantity'] as num?) ?? 1).toDouble();
          final lineTotal = ((l['total'] as num?) ??
                  (qty * ((l['unit_price'] as num?) ?? 0)))
              .toDouble();
          final savedCost = ((l['cost_price'] as num?) ?? 0).toDouble();
          final currentCost = ((im?['buy_price'] as num?) ?? 0).toDouble();
          final unitCost = savedCost > 0 ? savedCost : currentCost;
          final rawCostCur = '${l['cost_currency'] ?? ''}'.trim();
          final costCur = rawCostCur.isNotEmpty
              ? rawCostCur
              : '${im?['currency'] ?? t.currency}'.trim();
          final sameCurrencyCost = unitCost <= 0 ||
              costCur.isEmpty ||
              costCur.toUpperCase() == t.currency.toUpperCase();
          final rawFactor = ((l['unit_factor'] as num?) ?? 1).toDouble();
          final unitFactor =
              (rawFactor.isFinite && rawFactor > 0) ? rawFactor : 1.0;
          double? effectiveUnitCost;
          if (unitCost <= 0) {
            effectiveUnitCost = 0.0;
          } else if (sameCurrencyCost) {
            effectiveUnitCost = unitCost;
          } else {
            final rf = curRates[costCur.toUpperCase()];
            final rt = (t.rate.isFinite && t.rate > 0 && t.rate != 1.0)
                ? t.rate
                : curRates[t.currency.trim().toUpperCase()];
            if (rf != null && rt != null && rf > 0 && rt > 0) {
              effectiveUnitCost = (unitCost * rf) / rt;
            }
          }
          if (effectiveUnitCost != null) {
            eligibleRawRev += lineTotal;
            if (effectiveUnitCost > 0) {
              matchedCost += effectiveUnitCost * qty * unitFactor;
            }
          }
        }
        costByCur[t.currency] =
            (costByCur[t.currency] ?? 0.0) + (isRet ? -matchedCost : matchedCost);
        final discountFactor =
            (totalRawLineRev > 0 && t.amount < totalRawLineRev)
                ? (t.amount / totalRawLineRev)
                : 1.0;
        final double effectiveRevForProfit;
        if (sectionId == null &&
            categoryId == null &&
            itemId == null &&
            eligibleRawRev == totalRawLineRev) {
          effectiveRevForProfit = t.amount;
        } else {
          effectiveRevForProfit = eligibleRawRev * discountFactor;
        }
        final txProfit = effectiveRevForProfit - matchedCost;
        txProfitDelta = isRet ? -txProfit : txProfit;
        profitByCur[t.currency] =
            (profitByCur[t.currency] ?? 0.0) + txProfitDelta;
      }

      final analyticsTargetCur =
          (filterCur.isNotEmpty && filterCur != 'all')
              ? filterCur.toUpperCase()
              : defCurrencyCode;
      final convEffectiveAmount =
          convertAmt(effectiveAmount, t.currency, analyticsTargetCur);
      final convProfitDelta =
          convertAmt(txProfitDelta, t.currency, analyticsTargetCur);

      final bucketKey = singleDay
          ? '${t.date.hour.toString().padLeft(2, '0')}:00'
          : '${t.date.year.toString().padLeft(4, '0')}-${t.date.month.toString().padLeft(2, '0')}-${t.date.day.toString().padLeft(2, '0')}';
      final prevBucket = timelineMap[bucketKey] ??
          (sales: 0.0, returns: 0.0, profit: 0.0, count: 0, retCount: 0);
      timelineMap[bucketKey] = (
        sales: prevBucket.sales + (isRet ? 0.0 : convEffectiveAmount),
        returns: prevBucket.returns + (isRet ? convEffectiveAmount : 0.0),
        profit: prevBucket.profit + convProfitDelta,
        count: prevBucket.count + (isRet ? 0 : 1),
        retCount: prevBucket.retCount + (isRet ? 1 : 0),
      );

      final devLabel = deviceNames[txDevId] ??
          (txDevId == requireDeviceId ? 'هذا الجهاز' : txDevId);
      final prevDev =
          deviceTotals[txDevId] ?? (name: devLabel, amount: 0.0, count: 0);
      deviceTotals[txDevId] = (
        name: devLabel,
        amount: prevDev.amount +
            (isRet ? -convEffectiveAmount : convEffectiveAmount),
        count: prevDev.count + (isRet ? 0 : 1),
      );

      final usrLabel =
          (txUserId != null ? userNames[txUserId] : null) ?? 'المدير / الكاشير';
      final prevUsr =
          userTotals[txUserId] ?? (name: usrLabel, amount: 0.0, count: 0);
      userTotals[txUserId] = (
        name: usrLabel,
        amount: prevUsr.amount +
            (isRet ? -convEffectiveAmount : convEffectiveAmount),
        count: prevUsr.count + (isRet ? 0 : 1),
      );

      // [R3-C09] تضمين المرتجعات وتطبيق معامل الخصم (discountFactor) على
      // توزيع الأقسام والفئات والأصناف لتطابق صافي المبيعات الفعلي.
      {
        final sign = isRet ? -1.0 : 1.0;
        final cntDelta = isRet ? 0 : 1;
        if (matchedLines.isEmpty) {
          final prevSec =
              sectionTotals[null] ?? (name: 'عام', amount: 0.0, count: 0);
          sectionTotals[null] = (
            name: 'عام',
            amount: prevSec.amount + (sign * convEffectiveAmount),
            count: prevSec.count + cntDelta,
          );
        } else {
          final allRawRev = matchedLines.fold<double>(0.0, (s, l) {
            final q = ((l['quantity'] as num?) ?? 1).toDouble();
            final lt = ((l['total'] as num?) ??
                    (q * ((l['unit_price'] as num?) ?? 0)))
                .toDouble();
            return s + lt;
          });
          final lineDiscountFactor =
              (allRawRev > 0 && t.amount < allRawRev)
                  ? (t.amount / allRawRev)
                  : 1.0;
          for (final l in matchedLines) {
            final lid = l['item_id'] as int?;
            final im = lid != null ? itemMeta[lid] : null;
            final lCatId = im?['category_id'] as int?;
            final lSecId = (im?['section_id'] as int?) ??
                (lCatId != null ? categorySection[lCatId] : null);
            final qty = ((l['quantity'] as num?) ?? 1).toDouble();
            final rawLineAmt = ((l['total'] as num?) ??
                    (qty * ((l['unit_price'] as num?) ?? 0)))
                .toDouble();
            final lineAmt = sign *
                convertAmt(
                  rawLineAmt * lineDiscountFactor,
                  t.currency,
                  analyticsTargetCur,
                );
            final secName =
                (lSecId != null ? sectionNames[lSecId] : null) ?? 'عام';
            final prevSec = sectionTotals[lSecId] ??
                (name: secName, amount: 0.0, count: 0);
            sectionTotals[lSecId] = (
              name: secName,
              amount: prevSec.amount + lineAmt,
              count: prevSec.count + cntDelta,
            );
            final catName =
                (lCatId != null ? categoryNames[lCatId] : null) ?? 'عام';
            final prevCat = categoryTotals[lCatId] ??
                (name: catName, amount: 0.0, count: 0);
            categoryTotals[lCatId] = (
              name: catName,
              amount: prevCat.amount + lineAmt,
              count: prevCat.count + cntDelta,
            );
            final itName = '${l['name'] ?? im?['name'] ?? 'صنف'}';
            final prevIt = itemTotals[lid] ??
                (name: itName, amount: 0.0, qty: 0.0, count: 0);
            itemTotals[lid] = (
              name: itName,
              amount: prevIt.amount + lineAmt,
              qty: prevIt.qty + (sign * qty),
              count: prevIt.count + cntDelta,
            );
          }
        }
      }

      final accName = t.accountId != null
          ? (accountNames[t.accountId!] ?? 'عميل نقدي')
          : 'عميل نقدي';
      final itemsSummary = matchedLines
          .map((l) =>
              '${l['name'] ?? 'صنف'} × ${((l['quantity'] as num?) ?? 1).toStringAsFixed(0)}')
          .join('، ');
      filteredInvoices.add({
        'id': tid,
        'reference': t.reference.isNotEmpty ? t.reference : '$tid',
        'date': t.date.toIso8601String(),
        'amount': effectiveAmount,
        'currency': t.currency,
        'isReturn': isRet,
        'isCash': isCash,
        'accountName': accName.isEmpty ? 'عميل نقدي' : accName,
        'deviceName': devLabel,
        'userName': usrLabel,
        'description': t.description,
        'itemsSummary': itemsSummary,
      });
    }

    // إبقاء netByCur موقّعاً (سالب عند تجاوز المرتجعات للمبيعات) ليتطابق مع صافي الربح والتسلسل الزمني.

    // تعبئة السلسلة الزمنية الكثيفة (بالساعات لليوم الواحد، وبالأيام للنطاقات الأكبر)
    final denseBucketKeys = <String>[];
    if (timelineMap.isNotEmpty || filteredInvoices.isNotEmpty) {
      if (singleDay) {
        final now = DateTime.now();
        final isToday = from.year == now.year &&
            from.month == now.month &&
            from.day == now.day;
        var maxHour = isToday ? now.hour : 23;
        for (final k in timelineMap.keys) {
          final hh = int.tryParse(k.split(':').first) ?? 0;
          if (hh > maxHour) maxHour = hh;
        }
        for (var h = 0; h <= maxHour.clamp(0, 23); h++) {
          denseBucketKeys.add('${h.toString().padLeft(2, '0')}:00');
        }
      } else if (from != null && to != null) {
        var curDay = DateTime(from.year, from.month, from.day);
        final endDay = DateTime(to.year, to.month, to.day);
        final totalDays = endDay.difference(curDay).inDays;
        if (totalDays >= 0 && totalDays <= 366) {
          for (var i = 0; i <= totalDays; i++) {
            final d = curDay.add(Duration(days: i));
            denseBucketKeys.add(
              '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}',
            );
          }
        } else {
          denseBucketKeys.addAll(timelineMap.keys.toList()..sort());
        }
      } else {
        denseBucketKeys.addAll(timelineMap.keys.toList()..sort());
      }
    }

    double totalTimelineBase = 0;
    for (final k in denseBucketKeys) {
      final b = timelineMap[k];
      if (b != null) {
        totalTimelineBase +=
            filterType == 'return' ? b.returns : (b.sales + b.returns);
      }
    }
    final timeline = <Map<String, Object?>>[];
    double? prevFocusVal;
    for (final k in denseBucketKeys) {
      final b = timelineMap[k] ??
          (sales: 0.0, returns: 0.0, profit: 0.0, count: 0, retCount: 0);
      final netVal = b.sales - b.returns;
      final focusVal = filterType == 'return' ? b.returns : netVal;
      final pct = totalTimelineBase > 0
          ? ((focusVal / totalTimelineBase) * 100.0).clamp(0.0, 100.0)
          : 0.0;
      final double delta = prevFocusVal == null ? 0.0 : (focusVal - prevFocusVal);
      final double? deltaPercent;
      if (prevFocusVal == null) {
        deltaPercent = null;
      } else if (prevFocusVal == 0) {
        deltaPercent = focusVal > 0 ? 100.0 : (focusVal < 0 ? -100.0 : 0.0);
      } else {
        deltaPercent = ((delta / prevFocusVal.abs()) * 100.0);
      }
      prevFocusVal = focusVal;
      timeline.add(<String, Object?>{
        'label': k,
        'sales': b.sales,
        'returns': b.returns,
        'net': netVal,
        if (isOwner) 'profit': b.profit,
        'count': b.count,
        'returnCount': b.retCount,
        'percent': pct,
        'delta': delta,
        'deltaPercent': deltaPercent,
      });
    }

    List<Map<String, Object?>> buildRankedBreakdown<K>(
      Map<K, ({String name, double amount, int count})> src,
    ) {
      final total =
          src.values.fold<double>(0.0, (s, e) => s + (e.amount > 0 ? e.amount : 0));
      final list = <Map<String, Object?>>[
        for (final e in src.entries)
          if (e.value.amount > 0 || e.value.count > 0)
            {
              'id': e.key,
              'name': e.value.name,
              'amount': e.value.amount,
              'count': e.value.count,
              'percent': total > 0
                  ? ((e.value.amount / total) * 100.0).clamp(0.0, 100.0)
                  : 0.0,
            },
      ];
      list.sort(
          (a, b) => ((b['amount'] as double)).compareTo(a['amount'] as double));
      return list;
    }

    final totalItemAmt = itemTotals.values
        .fold<double>(0.0, (s, e) => s + (e.amount > 0 ? e.amount : 0));
    final byItemList = <Map<String, Object?>>[
      for (final e in itemTotals.entries)
        if (e.value.amount > 0 || e.value.count > 0)
          {
            'id': e.key,
            'name': e.value.name,
            'amount': e.value.amount,
            'qty': e.value.qty,
            'count': e.value.count,
            'percent': totalItemAmt > 0
                ? ((e.value.amount / totalItemAmt) * 100.0).clamp(0.0, 100.0)
                : 0.0,
          },
    ]..sort(
        (a, b) => ((b['amount'] as double)).compareTo(a['amount'] as double));

    final double totalCostSum;
    if (costByCur.isEmpty) {
      totalCostSum = 0.0;
    } else if (costByCur.length == 1) {
      totalCostSum = costByCur.values.first;
    } else {
      totalCostSum = costByCur.entries.fold<double>(
        0.0,
        (sum, e) => sum + convertAmt(e.value, e.key, defCurrencyCode),
      );
    }

    return {
      'allowed': true,
      'isOwner': isOwner,
      'invoiceCount': invoiceCount,
      'returnCount': returnCount,
      'grossByCurrency': grossByCur,
      'returnsByCurrency': returnsByCur,
      'netByCurrency': netByCur,
      'cashByCurrency': cashByCur,
      'creditByCurrency': creditByCur,
      if (isOwner) 'profitByCurrency': profitByCur,
      'costByCurrency': costByCur,
      'totalCost': totalCostSum,
      'timeline': timeline,
      'bySection': buildRankedBreakdown(sectionTotals),
      'byCategory': buildRankedBreakdown(categoryTotals),
      'byItem': byItemList,
      'byDevice': buildRankedBreakdown(deviceTotals),
      'byUser': buildRankedBreakdown(userTotals),
      'invoices': filteredInvoices,
      'availableCurrencies': allCurrencies.toList(),
      'availableSections': [
        for (final r in secRows)
          if (r['id'] is int) {'id': r['id'], 'name': '${r['name'] ?? 'عام'}'},
      ],
      'availableCategories': [
        for (final r in catRows)
          if (r['id'] is int)
            {
              'id': r['id'],
              'name': '${r['name'] ?? 'عام'}',
              'sectionId': r['section_id'],
            },
      ],
      'availableItems': [
        for (final r in itemRows)
          if (r['id'] is int)
            {
              'id': r['id'],
              'name': '${r['name'] ?? ''}',
              'categoryId': r['category_id'],
              'sectionId': r['section_id'],
            },
      ],
      'availableDevices': [
        for (final r in devRows)
          {'id': '${r['id'] ?? ''}', 'name': '${r['name'] ?? r['id'] ?? 'جهاز'}'},
      ],
      'availableUsers': [
        for (final r in usrRows)
          if (r['id'] is int) {'id': r['id'], 'name': '${r['name'] ?? 'موظف'}'},
      ],
    };
  }

  /// البحث في فواتير المبيعات (النقدية والآجلة) برقم الفاتورة أو المعرّف أو اسم العميل.
  Future<List<Tx>> searchSalesInvoices({
    String query = '',
    int limit = 100,
  }) async {
    final db = await _db;
    final q = query.trim();
    final cleanNum = q.replaceAll('#', '').trim();
    final whereParts = <String>[
      "(t.deleted_at IS NULL OR t.deleted_at = '')",
      "COALESCE(t.doc_kind, '') NOT IN ('purchase', 'purchase_payment', 'purchase_return', 'sale_payment')",
      "t.description NOT LIKE 'دفعة مقدمة من فاتورة%'",
      "("
          "EXISTS (SELECT 1 FROM transaction_items ti WHERE ti.tx_id = t.id) OR "
          "t.description LIKE 'فاتورة نقدية مدفوعة%' OR "
          "t.description LIKE 'فاتورة مبيعات%'"
          ")",
      "t.description NOT LIKE 'مرتجع %'",
    ];
    final args = <Object?>[];
    if (q.isNotEmpty) {
      whereParts.add(
        '('
        't.reference LIKE ? OR '
        'CAST(t.id AS TEXT) LIKE ? OR '
        't.description LIKE ? OR '
        't.notes LIKE ? OR '
        "EXISTS (SELECT 1 FROM accounts a WHERE a.id = t.account_id AND COALESCE(NULLIF(TRIM(a.workspace_id), ''), ?) = ? AND (a.name LIKE ? OR a.phone LIKE ?))"
        ')',
      );
      final likeClean = '%$cleanNum%';
      final likeRaw = '%$q%';
      args.addAll([likeClean, likeClean, likeRaw, likeRaw, requireWorkspaceId, requireWorkspaceId, likeRaw, likeRaw]);
    }
    final searchSalesWs = requireWorkspaceId;
    whereParts.add("COALESCE(NULLIF(TRIM(t.workspace_id), ''), ?) = ?");
    args.addAll([searchSalesWs, searchSalesWs]);
    final rows = await db.rawQuery(
      'SELECT t.* FROM transactions t '
      'WHERE ${whereParts.join(' AND ')} '
      'ORDER BY '
      'CASE WHEN t.reference = ? OR CAST(t.id AS TEXT) = ? THEN 0 ELSE 1 END ASC, '
      't.date DESC, t.id DESC '
      'LIMIT ?',
      [...args, cleanNum, cleanNum, limit],
    );
    return rows.map(Tx.fromMap).toList();
  }

  /// الكميات التي سبق إرجاعها من فاتورة مبيعات محددة (مفهرسة بمعرّف الصنف أو اسمه).
  Future<Map<String, double>> returnedQuantitiesForInvoice(int originalTxId) async {
    final db = await _db;
    final ws = requireWorkspaceId;
    final marker = '[ORIG_TX:$originalTxId]';
    final txRows = await db.query(
      'transactions',
      columns: ['id'],
      where:
          "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND (deleted_at IS NULL OR deleted_at = '') AND COALESCE(doc_kind, '') != 'sale_payment' AND (original_tx_id = ? OR notes LIKE ?)",
      whereArgs: [ws, ws, '$originalTxId', '%$marker%'],
    );
      final result = <String, double>{};
    for (final r in txRows) {
      final retTxId = r['id'] as int?;
      if (retTxId == null) continue;
      final lines = await transactionItems(retTxId);
      for (final line in lines) {
        if (line.itemId != null) {
          final idKey = 'id:${line.itemId}';
          result[idKey] = (result[idKey] ?? 0) + line.quantity;
          final unitKey =
              'id:${line.itemId}@${line.unit.trim()}:${line.normalizedUnitFactor}';
          result[unitKey] = (result[unitKey] ?? 0) + line.quantity;
        }
        final nameNorm = line.name.trim().toLowerCase();
        if (nameNorm.isNotEmpty) {
          final nameKey = 'name:$nameNorm';
          result[nameKey] = (result[nameKey] ?? 0) + line.quantity;
        }
      }
    }
    return result;
  }

  /// إجمالي المبالغ التي سبق استردادها/إرجاعها من فاتورة مبيعات محددة.
  Future<double> returnedAmountForInvoice(int originalTxId) async {
    final db = await _db;
    final ws = requireWorkspaceId;
    final marker = '[ORIG_TX:$originalTxId]';
    final txRows = await db.query(
      'transactions',
      columns: ['amount'],
      where:
          "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND (deleted_at IS NULL OR deleted_at = '') AND COALESCE(doc_kind, '') != 'sale_payment' AND (original_tx_id = ? OR notes LIKE ?)",
      whereArgs: [ws, ws, '$originalTxId', '%$marker%'],
    );
    return txRows.fold<double>(
      0.0,
      (sum, r) => sum + ((r['amount'] as num?)?.toDouble() ?? 0.0),
    );
  }

  /// [LED-C4] يحسب سقف النقد المدفوع فعلياً المتبقي القابل للاسترداد نقداً لفاتورة مبيعات مرتبطة بعميل.
  Future<double> _refundableCashRemainingInEx(
    DatabaseExecutor ex,
    int originalTxId, {
    required String workspaceId,
    required int decimals,
  }) async {
    final origRows = await ex.query(
      'transactions',
      where:
          "id = ? AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
      whereArgs: [originalTxId, workspaceId, workspaceId],
      limit: 1,
    );
    if (origRows.isEmpty) return 0.0;
    final orig = origRows.first;
    final origType = OpType.fromCode('${orig['type'] ?? 'debit'}');
    final origAccId = (orig['account_id'] as num?)?.toInt();
    final origAmt = ((orig['amount'] as num?) ?? 0.0).toDouble();
    if (origAccId == null || origType == OpType.revenue) {
      final prevRetRows = await ex.query(
        'transactions',
        columns: const <String>['amount'],
        where:
            "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND (deleted_at IS NULL OR deleted_at = '') AND COALESCE(doc_kind, '') != 'sale_payment' AND (original_tx_id = ? OR notes LIKE ?)",
        whereArgs: [workspaceId, workspaceId, '$originalTxId', '%[ORIG_TX:$originalTxId]%'],
      );
      final prevRet = prevRetRows.fold<double>(
        0.0,
        (s, r) => s + (((r['amount'] as num?) ?? 0.0).toDouble()),
      );
      return Fmt.roundMoney(
        (origAmt - prevRet).clamp(0.0, double.infinity),
        decimals,
      );
    }

    var paidOnInvoice = 0.0;
    final seenPayIds = <int>{};
    final taggedPayRows = await ex.query(
      'transactions',
      columns: const <String>['id', 'amount'],
      where:
          "id != ? AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND COALESCE(deleted_at, '') = '' AND type = ? AND notes LIKE ?",
      whereArgs: [
        originalTxId,
        workspaceId,
        workspaceId,
        OpType.inflow.code,
        '%[#sale_pay:$originalTxId]%',
      ],
    );
    for (final p in taggedPayRows) {
      final pid = (p['id'] as num?)?.toInt();
      if (pid != null && seenPayIds.add(pid)) {
        paidOnInvoice += ((p['amount'] as num?) ?? 0.0).toDouble();
      }
    }

    // توافق خلفي للدفعات المقدمة المسجلة قبل وسم [#sale_pay:<id>]
    final origCur = '${orig['currency'] ?? 'YER'}'.trim();
    final origDesc = '${orig['description'] ?? ''}'.trim();
    final origNotes = '${orig['notes'] ?? ''}'.trim();
    final origShiftId = (orig['shift_id'] as num?)?.toInt();
    final origCreatedDt = safeParseNullableDateTime(orig['created_at']);
    final isPartialSaleInvoice = origType == OpType.debit &&
        origCreatedDt != null &&
        (origDesc.startsWith('فاتورة مبيعات جزئية') ||
            origNotes.contains('طريقة الدفع: جزئي'));
    if (isPartialSaleInvoice) {
      final legacyPayRows = await ex.query(
        'transactions',
        columns: const <String>['id', 'amount', 'created_at', 'shift_id'],
        where:
            "id != ? AND account_id = ? AND currency = ? AND type = ? "
            "AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? "
            "AND COALESCE(deleted_at, '') = '' "
            "AND COALESCE(doc_kind, '') IN ('', 'sale_payment') "
            "AND description LIKE 'دفعة مقدمة من فاتورة مبيعات%' "
            "AND notes NOT LIKE '%[#sale_pay:%'",
        whereArgs: [
          originalTxId,
          origAccId,
          origCur,
          OpType.inflow.code,
          workspaceId,
          workspaceId,
        ],
      );
      for (final cand in legacyPayRows) {
        final pid = (cand['id'] as num?)?.toInt();
        if (pid == null || seenPayIds.contains(pid)) continue;
        final candDt = safeParseNullableDateTime(cand['created_at']);
        if (candDt == null) continue;
        if (candDt.difference(origCreatedDt).inMilliseconds.abs() > 5000) continue;
        final candAmt = ((cand['amount'] as num?) ?? 0.0).toDouble();
        if (candAmt <= 0 || candAmt >= origAmt) continue;
        final candShiftId = (cand['shift_id'] as num?)?.toInt();
        if (origShiftId != null && candShiftId != null && candShiftId != origShiftId) {
          continue;
        }
        seenPayIds.add(pid);
        paidOnInvoice += candAmt;
      }
    }

    final prevCashRows = await ex.query(
      'transactions',
      columns: const <String>['amount'],
      where:
          "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND (deleted_at IS NULL OR deleted_at = '') AND type = ? AND (original_tx_id = ? OR notes LIKE ?)",
      whereArgs: [
        workspaceId,
        workspaceId,
        OpType.expense.code,
        '$originalTxId',
        '%[ORIG_TX:$originalTxId]%',
      ],
    );
    final prevCashRefunded = prevCashRows.fold<double>(
      0.0,
      (s, r) => s + (((r['amount'] as num?) ?? 0.0).toDouble()),
    );
    return Fmt.roundMoney(
      (paidOnInvoice - prevCashRefunded).clamp(0.0, double.infinity),
      decimals,
    );
  }

  /// السقف النقدي المتاح للاسترداد نقداً على فاتورة مبيعات (للواجهات والفحوص).
  Future<double> refundableCashRemainingForInvoice(int originalTxId) async {
    final db = await _db;
    final rows = await db.query(
      'transactions',
      columns: const <String>['currency'],
      where: 'id = ?',
      whereArgs: [originalTxId],
      limit: 1,
    );
    final cur = rows.isEmpty ? 'YER' : '${rows.first['currency'] ?? 'YER'}';
    final dec = await _decimalsOf(cur);
    return _refundableCashRemainingInEx(
      db,
      originalTxId,
      workspaceId: requireWorkspaceId,
      decimals: dec,
    );
  }

  /// تنفيذ مرتجع مبيعات (كلي أو جزئي) لفاتورة محددة بشكل ذري:
  /// 1. يعيد الكميات المرتجعة فوراً إلى مخزون الأصناف (`StockKind.ret` => `+baseQuantity`) لتظهر في شاشة المبيعات.
  /// 2. يحتسب صافي قيمة المرتجع بعد توزيع خصم الفاتورة نسبياً ويقيّد إجمالي المرتجعات بصافي قيمة الفاتورة الأصلية.
  /// 3. يسجل القيد المالي للمرتجع (استرداد نقدي `expense` أو تخفيض مديونية العميل `credit`).
  /// 4. يوثق الأصناف المرتجعة ويربطها بالفاتورة الأصلية لمنع تكرار الإرجاع فوق الكمية المباعة.
  Future<int> processSalesReturn({
    required Tx originalTx,
    required List<InvoiceLine> returnLines,
    bool? refundCash,
    int? cashboxId,
    String reason = '',
  }) async {
    _ensureNotVisitMode();
    await _ensureCan('add_tx');
    if (originalTx.id == null) {
      throw ArgumentError('الفاتورة الأصلية غير صالحة لإجراء المرتجع.');
    }
    // [LED-C3] القفل التاريخي: منع تسجيل مرتجع على فاتورة تقع داخل الفترة المقفلة
    await _ensureNotAuditLocked(originalTx.id!);
    await _ensureNotAuditLockedDate(originalTx.date);
    final validLines = returnLines.where((l) => l.quantity > 0).toList();
    if (validLines.isEmpty) {
      throw ArgumentError('يرجى تحديد صنف واحد على الأقل بكمية أكبر من صفر للإرجاع.');
    }

    final db = await _db;
    final dec = await _decimalsOf(originalTx.currency);
    final nowDt = DateTime.now();
    final nowIso = nowDt.toIso8601String();
    final origRef = originalTx.reference.trim().isNotEmpty
        ? originalTx.reference.trim()
        : '${originalTx.id}';
    final me = await activeShiftOperatorUser();
    final cashier = (me?.name ?? '').trim();

    // إذا كانت الفاتورة الأصلية نقدية أو بدون حساب عميل يكون المرتجع نقدياً (مصروف/استرداد)،
    // وإذا كانت آجلة لحساب عميل يُقيد المرتجع افتراضياً «له» (credit) لتخفيض مديونيته ما لم يُختر الاسترداد النقدي.
    final isCashRefund = refundCash ??
        (originalTx.accountId == null || originalTx.type == OpType.revenue);
    final returnOpType = (isCashRefund || originalTx.accountId == null)
        ? OpType.expense
        : OpType.credit;

    late final int returnTxId;

    // (PR-2) نحدد معرف سند المرتجع مسبقاً لتوسيم حركات الإرجاع به —
    // حتى يستطيع حذف المرتجع عكس حركاته حصراً (دون غيره من مرتجعات
    // نفس الفاتورة)، ويبقى الاسترجاع من المهملات متعادلاً معه.
    final plannedRetId = newGlobalId();

    await db.transaction((txn) async {
      final ws = requireWorkspaceId;
      final rec = SyncRecorder(
        db: txn,
        deviceId: requireDeviceId,
        workspaceId: ws,
        userId: me?.id ?? await _effectiveActorUserId(executor: txn),
      );

      // 0. فحص صارم لسقف المرتجعات بالوحدة الأساسية وبصافي قيمة الفاتورة بعد الخصم
      final origTxRows = await txn.query(
        'transactions',
        columns: ['amount'],
        where: "id = ? AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
        whereArgs: [originalTx.id, ws, ws],
        limit: 1,
      );
      final origNetAmount = (origTxRows.isNotEmpty
              ? (origTxRows.first['amount'] as num?)?.toDouble()
              : null) ??
          originalTx.amount;
      final origItemRows = await txn.query(
        'transaction_items',
        where: 'tx_id = ?',
        whereArgs: [originalTx.id],
      );
      final prevReturnTxs = await txn.query(
        'transactions',
        columns: ['id', 'amount'],
        where:
            "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND (deleted_at IS NULL OR deleted_at = '') AND COALESCE(doc_kind, '') != 'sale_payment' AND (original_tx_id = ? OR notes LIKE ?)",
        whereArgs: [ws, ws, '${originalTx.id}', '%[ORIG_TX:${originalTx.id}]%'],
      );
      final prevReturnedAmount = prevReturnTxs.fold<double>(
        0.0,
        (sum, r) => sum + ((r['amount'] as num?)?.toDouble() ?? 0.0),
      );

      late final List<InvoiceLine> effectiveLines;
      late final double returnAmount;
      List<InvoiceLine> origItemsForCost = const [];

      if (origItemRows.isNotEmpty) {
        final origItems = origItemRows.map(InvoiceLine.fromMap).toList();
        origItemsForCost = origItems;
        final soldById = <int, double>{};
        final soldByName = <String, double>{};
        var totalSoldBaseQty = 0.0;
        for (final l in origItems) {
          totalSoldBaseQty += l.baseQuantity;
          final nameKey = l.name.trim().toLowerCase();
          if (l.itemId != null) {
            soldById[l.itemId!] = (soldById[l.itemId!] ?? 0.0) + l.baseQuantity;
          }
          if (nameKey.isNotEmpty) {
            soldByName[nameKey] = (soldByName[nameKey] ?? 0.0) + l.baseQuantity;
          }
        }

        final returnedById = <int, double>{};
        final returnedByName = <String, double>{};
        var totalPrevReturnedBaseQty = 0.0;
        if (prevReturnTxs.isNotEmpty) {
          final retIds =
              prevReturnTxs.map((r) => r['id']).whereType<int>().toList();
          if (retIds.isNotEmpty) {
            final placeholders = List.filled(retIds.length, '?').join(',');
            final prevLines = await txn.query(
              'transaction_items',
              where: 'tx_id IN ($placeholders)',
              whereArgs: retIds,
            );
            for (final r in prevLines) {
              final l = InvoiceLine.fromMap(r);
              totalPrevReturnedBaseQty += l.baseQuantity;
              final nameKey = l.name.trim().toLowerCase();
              if (l.itemId != null) {
                returnedById[l.itemId!] =
                    (returnedById[l.itemId!] ?? 0.0) + l.baseQuantity;
              }
              if (nameKey.isNotEmpty) {
                returnedByName[nameKey] =
                    (returnedByName[nameKey] ?? 0.0) + l.baseQuantity;
              }
            }
          }
        }

        final reqById = <int, double>{};
        final reqByName = <String, double>{};
        var totalNowReturningBaseQty = 0.0;
        for (final line in validLines) {
          totalNowReturningBaseQty += line.baseQuantity;
          final nameKey = line.name.trim().toLowerCase();
          final hasIdMatch =
              line.itemId != null && soldById.containsKey(line.itemId!);
          final hasNameMatch =
              nameKey.isNotEmpty && soldByName.containsKey(nameKey);
          if (!hasIdMatch && !hasNameMatch) {
            throw StateError(
              'الصنف "${line.name}" غير مدرج ضمن أصناف الفاتورة الأصلية #$origRef.',
            );
          }
          if (hasIdMatch) {
            final itemId = line.itemId!;
            final nextReq = (reqById[itemId] ?? 0.0) + line.baseQuantity;
            reqById[itemId] = nextReq;
            final remaining =
                (soldById[itemId] ?? 0.0) - (returnedById[itemId] ?? 0.0);
            if (nextReq > remaining + 1e-6) {
              throw StateError(
                'الكمية المرتجعة للصنف "${line.name}" تتجاوز الكمية المتبقية القابلة للإرجاع.',
              );
            }
          } else {
            final nextReq = (reqByName[nameKey] ?? 0.0) + line.baseQuantity;
            reqByName[nameKey] = nextReq;
            final remaining =
                (soldByName[nameKey] ?? 0.0) - (returnedByName[nameKey] ?? 0.0);
            if (nextReq > remaining + 1e-6) {
              throw StateError(
                'الكمية المرتجعة للصنف "${line.name}" تتجاوز الكمية المتبقية القابلة للإرجاع.',
              );
            }
          }
        }

        final isReturningAllRemaining =
            totalPrevReturnedBaseQty + totalNowReturningBaseQty >=
                totalSoldBaseQty - 1e-6;
        final computed = SalesReturnMath.resolve(
          invoiceNetAmount: origNetAmount,
          prevReturnedAmount: prevReturnedAmount,
          originalLines: origItems,
          requestedLines: validLines,
          decimals: dec,
          isReturningAllRemaining: isReturningAllRemaining,
        );
        effectiveLines = computed.adjustedLines;
        returnAmount = computed.returnAmount;
      } else {
        effectiveLines = validLines;
        final rawTotal = validLines.fold<double>(0, (s, l) => s + l.total);
        returnAmount = Fmt.roundMoney(rawTotal, dec);
      }

      if (prevReturnedAmount + returnAmount > origNetAmount + 1e-6) {
        throw StateError(
          'إجمالي قيمة المرتجعات يتجاوز صافي قيمة الفاتورة الأصلية #$origRef بعد الخصم.',
        );
      }
      if (returnAmount <= 0) {
        throw StateError(
          'صافي المبلغ القابل للإرجاع لهذه الفاتورة يساوي صفراً.',
        );
      }

      // [C1] تحديد مخزن الفاتورة الأصلية (أو المخزن الرئيسي الموحّد للمنشأة)
      final returnWhId = originalTx.warehouseId ??
          await _resolveCanonicalMainWarehouseIdInTxn(txn);

      // 1. إعادة الأصناف المرتجعة إلى المخزون والمبيعات
      final resolvedLines = <InvoiceLine>[];
      for (final line in effectiveLines) {
        int? targetItemId = line.itemId;
        if (targetItemId != null) {
          final check = await txn.query(
            'items',
            columns: ['id'],
            where: 'id = ?',
            whereArgs: [targetItemId],
            limit: 1,
          );
          if (check.isEmpty) targetItemId = null;
        }
        // إن لم يكن للصنف معرّف مربوط في السطر، نبحث عنه بالاسم في جدول الأصناف
        if (targetItemId == null && line.name.trim().isNotEmpty) {
          final byName = await txn.query(
            'items',
            columns: ['id'],
            where:
                "LOWER(TRIM(name)) = LOWER(TRIM(?)) AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND is_deleted = 0",
            whereArgs: [line.name.trim(), ws, ws],
            limit: 1,
          );
          if (byName.isNotEmpty) {
            targetItemId = byName.first['id'] as int?;
          }
        }

        if (targetItemId != null) {
          final prevRows = await txn.query(
            'items',
            where: 'id = ?',
            whereArgs: [targetItemId],
            limit: 1,
          );
          final prevRow = prevRows.isNotEmpty ? prevRows.first : null;
          final wasHidden = prevRow != null &&
              (((prevRow['archived'] as num?)?.toInt() ?? 0) != 0 ||
                  ((prevRow['is_deleted'] as num?)?.toInt() ?? 0) != 0 ||
                  ((prevRow['is_active'] as num?)?.toInt() ?? 1) != 1 ||
                  '${prevRow['deleted_at'] ?? ''}'.trim().isNotEmpty);
          // تفعيل الصنف وإلغاء الحذف اللين إن كان مؤرشفاً أو محذوفاً ليظهر فوراً في القوائم ونقاط البيع والمزامنة
          await txn.update(
            'items',
            {
              'archived': 0,
              'is_deleted': 0,
              'is_active': 1,
              'deleted_at': '',
              'restore_op_id': '',
              'updated_at': nowIso,
            },
            where: 'id = ?',
            whereArgs: [targetItemId],
          );
          if (wasHidden) {
            final restoredRows = await txn.query(
              'items',
              where: 'id = ?',
              whereArgs: [targetItemId],
              limit: 1,
            );
            if (restoredRows.isNotEmpty) {
              await rec.record(
                entityType: EntityKind.item,
                entityId: '$targetItemId',
                opType: OpKind.restore,
                payload: Map<String, Object?>.from(restoredRows.first),
              );
            }
          }
          await _applyStockMoveInTxn(
            txn,
            rec,
            StockMove(
              itemId: targetItemId,
              quantity: line.baseQuantity,
              kind: StockKind.ret,
              unitPrice: line.normalizedUnitFactor > 1
                  ? line.unitPrice / line.normalizedUnitFactor
                  : line.unitPrice,
              accountId: originalTx.accountId,
              warehouseId: returnWhId,
              date: nowDt,
              createdAt: nowDt,
              notes: 'مرتجع مبيعات الفاتورة #$origRef [#ret:$plannedRetId]',
            ),
          );
        }

        resolvedLines.add(
          InvoiceLine(
            itemId: targetItemId ?? line.itemId,
            name: line.name,
            unit: line.unit,
            quantity: line.quantity,
            unitPrice: line.unitPrice,
            total: line.total,
            costPrice: line.costPrice,
            costCurrency: line.costCurrency,
            unitFactor: line.normalizedUnitFactor,
          ),
        );
      }

      // 2. إنشاء عملية المرتجع المالية
      final retRef = await _nextSequence(txn, 'counter_tx', table: 'transactions');
      final itemsSummary = resolvedLines
          .map((l) => '${l.name} (${Fmt.qty(l.quantity)} ${l.unit})')
          .join('، ');
      final notesParts = <String>[
        'مرتجع من الفاتورة #$origRef',
        'الأصناف المرتجعة: $itemsSummary',
        if (reason.trim().isNotEmpty) 'السبب: ${reason.trim()}',
        '[ORIG_TX:${originalTx.id}]',
      ];
      final resolvedRetShiftId = await ShiftService.ensureOpenShiftIdInTxn(
        txn,
        workspaceId: requireWorkspaceId,
        deviceId: _deviceId ?? '',
        user: me,
      );
      // [LED-C4] ضبط الاسترداد النقدي لفاتورة العميل/الجزئية بسقف المدفوع نقداً وتخفيض الذمة بالمتبقي، وتوحيد معامل الصرف
      final curRates = await _loadCurrencyRatesInEx(txn);
      final normRetCur = originalTx.currency.trim().toUpperCase();
      final resolvedRetRate = (originalTx.rate.isFinite &&
              originalTx.rate > 0 &&
              originalTx.rate != 1.0)
          ? originalTx.rate
          : (curRates[normRetCur] ?? 1.0);

      var primaryReturnAmount = returnAmount;
      var companionCreditAmount = 0.0;
      if (returnOpType == OpType.expense &&
          originalTx.accountId != null &&
          originalTx.type != OpType.revenue) {
        final cashCap = await _refundableCashRemainingInEx(
          txn,
          originalTx.id!,
          workspaceId: requireWorkspaceId,
          decimals: dec,
        );
        if (cashCap <= 1e-6) {
          throw StateError(
            'لا يمكن الاسترداد نقداً لفاتورة آجلة لم يُدفع منها مبلغ نقدي؛ استخدم «خصم من حساب العميل».',
          );
        }
        if (returnAmount > cashCap + 1e-6) {
          primaryReturnAmount = cashCap;
          companionCreditAmount = Fmt.roundMoney(
            (returnAmount - primaryReturnAmount).clamp(0.0, double.infinity),
            dec,
          );
        }
      }

      final retExplicitCbId =
          (isCashRefund || returnOpType == OpType.expense)
              ? (cashboxId ?? originalTx.cashboxId)
              : null;
      final retPayChannelMatch =
          RegExp(r'\[PAY_CHANNEL:([^\]]+)\]').firstMatch(originalTx.notes);
      final retPayChannel = retPayChannelMatch?.group(1)?.trim();
      final retTx = Tx(
        type: returnOpType,
        accountId: isCashRefund ? null : originalTx.accountId,
        amount: primaryReturnAmount,
        currency: originalTx.currency,
        rate: resolvedRetRate,
        date: nowDt,
        description: 'مرتجع مبيعات فاتورة #$origRef',
        notes: notesParts.join(' | '),
        reference: retRef,
        docKind: 'sale_return',
        warehouseId: returnWhId,
        cashboxId: retExplicitCbId,
        createdByUserId: me?.id ?? await _effectiveActorUserId(executor: txn),
        cashierName: cashier,
        shiftId: resolvedRetShiftId,
        syncState: 'pending',
        createdAt: nowDt,
        updatedAt: nowDt,
      );

      final retMap = retTx.toMap();
      retMap['workspace_id'] = requireWorkspaceId;
      retMap['original_tx_id'] = '${originalTx.id}';
      retMap['id'] = plannedRetId; // (PR-2) نفس المعرف الموسوم في حركات الإرجاع
      retMap['updated_at'] = nowIso;
      returnTxId = await txn.insert('transactions', retMap);

      // [C1] ربط مرتجع المبيعات النقدي بحركة صرف (out) في cashbox_moves
      int? resolvedRetCbId;
      if (returnOpType == OpType.expense) {
        resolvedRetCbId = await _syncCashboxMoveForTxInTxn(
          txn,
          rec,
          txId: returnTxId,
          type: returnOpType,
          amount: primaryReturnAmount,
          currency: originalTx.currency,
          rate: resolvedRetRate,
          explicitCashboxId: retExplicitCbId,
          shiftId: resolvedRetShiftId,
          date: nowDt,
          description: 'استرداد نقدي لمرتجع مبيعات فاتورة #$origRef',
          refKind: 'sale_return',
          payChannel: (retPayChannel != null && retPayChannel.isNotEmpty)
              ? retPayChannel
              : null,
          actorUserId: me?.id ?? await _effectiveActorUserId(executor: txn),
        );
      }

      // [LED-C4] قيد مرافق بخصم المتبقي من ذمة العميل إذا تجاوز المرتجع سقف النقد المدفوع على الفاتورة الجزئية
      if (companionCreditAmount > 1e-6 && originalTx.accountId != null) {
        final compNowDt = nowDt.add(const Duration(milliseconds: 1));
        final compRef =
            await _nextSequence(txn, 'counter_tx', table: 'transactions');
        final compId = newGlobalId();
        final compTx = Tx(
          id: compId,
          type: OpType.credit,
          accountId: originalTx.accountId,
          accountKind: originalTx.accountKind,
          amount: companionCreditAmount,
          currency: originalTx.currency,
          rate: resolvedRetRate,
          date: nowDt,
          description: 'خصم متبقي مرتجع مبيعات فاتورة #$origRef',
          notes:
              'تخفيض ذمة العميل عن مرتجع الفاتورة #$origRef | [ORIG_TX:${originalTx.id}] [#ret_credit:$returnTxId]',
          reference: compRef,
          docKind: 'sale_return_credit',
          createdByUserId: me?.id ?? await _effectiveActorUserId(executor: txn),
          cashierName: cashier,
          shiftId: resolvedRetShiftId,
          syncState: 'pending',
          createdAt: compNowDt,
          updatedAt: compNowDt,
        );
        final compMap = compTx.toMap();
        compMap['workspace_id'] = requireWorkspaceId;
        compMap['original_tx_id'] = '${originalTx.id}';
        compMap['id'] = compId;
        compMap['updated_at'] = nowIso;
        await txn.insert('transactions', compMap);
        await rec.record(
          entityType: EntityKind.tx,
          entityId: '$compId',
          opType: OpKind.create,
          payload: Map<String, Object?>.from(compMap)
            ..['items'] = const <Map<String, Object?>>[],
        );
      }

      for (final line in resolvedLines) {
        var effectiveCost = line.costPrice;
        var effectiveCostCur = line.costCurrency;
        // [WAC-H3.4] توريث التكلفة التاريخية من سطر الفاتورة الأصلية قبل الرجوع لسعر الشراء الحالي
        if (effectiveCost <= 0 && origItemsForCost.isNotEmpty) {
          final normName = line.name.trim().toLowerCase();
          InvoiceLine? matchedOrig;
          if (line.itemId != null) {
            for (final orig in origItemsForCost) {
              if (orig.itemId == line.itemId && orig.costPrice > 0) {
                matchedOrig = orig;
                break;
              }
            }
          }
          if (matchedOrig == null && normName.isNotEmpty) {
            for (final orig in origItemsForCost) {
              if (orig.name.trim().toLowerCase() == normName &&
                  orig.costPrice > 0) {
                matchedOrig = orig;
                break;
              }
            }
          }
          if (matchedOrig != null) {
            effectiveCost = matchedOrig.costPrice;
            effectiveCostCur = matchedOrig.costCurrency.trim().isNotEmpty
                ? matchedOrig.costCurrency
                : originalTx.currency;
          }
        }
        if (effectiveCost <= 0 && line.itemId != null) {
          final itemRows = await txn.query(
            'items',
            columns: const <String>['buy_price', 'currency'],
            where: 'id = ?',
            whereArgs: [line.itemId!],
            limit: 1,
          );
          if (itemRows.isNotEmpty) {
            effectiveCost = ((itemRows.first['buy_price'] as num?) ?? 0).toDouble();
            effectiveCostCur = '${itemRows.first['currency'] ?? originalTx.currency}';
          }
        }
        final lm = InvoiceLine(
          itemId: line.itemId,
          name: line.name,
          unit: line.unit,
          quantity: line.quantity,
          unitPrice: line.unitPrice,
          total: line.total,
          costPrice: effectiveCost,
          costCurrency: effectiveCostCur,
          unitFactor: line.normalizedUnitFactor,
        ).toMap(transactionId: returnTxId);
        lm['workspace_id'] = requireWorkspaceId;
        lm['id'] = newGlobalId();
        await txn.insert('transaction_items', lm);
      }

      final savedRet = Map<String, Object?>.from(retMap)..['id'] = returnTxId;
      savedRet['cashbox_id'] = resolvedRetCbId;
      await rec.record(
        entityType: EntityKind.tx,
        entityId: '$returnTxId',
        opType: OpKind.create,
        payload: savedRet..['items'] = await _lineMaps(txn, returnTxId),
      );

      // 3. تحديث ملاحظات الفاتورة الأصلية بتوثيق المرتجع
      final origRows = await txn.query(
        'transactions',
        where: 'id = ?',
        whereArgs: [originalTx.id],
        limit: 1,
      );
      if (origRows.isNotEmpty) {
        final prevNotes = '${origRows.first['notes'] ?? ''}'.trim();
        final returnStamp =
            'تم إرجاع ($itemsSummary) بمبلغ ${Fmt.num(returnAmount)} في ${Fmt.date(nowDt)} (سند #$retRef)';
        final updatedNotes =
            prevNotes.isEmpty ? returnStamp : '$prevNotes\n$returnStamp';
        await txn.update(
          'transactions',
          {'notes': updatedNotes, 'updated_at': nowIso},
          where: 'id = ?',
          whereArgs: [originalTx.id],
        );
        final updatedOrig = Map<String, Object?>.from(origRows.first)
          ..['notes'] = updatedNotes
          ..['updated_at'] = nowIso;
        await rec.record(
          entityType: EntityKind.tx,
          entityId: '${originalTx.id}',
          opType: OpKind.update,
          payload: updatedOrig
            ..['items'] = await _lineMaps(txn, originalTx.id!),
        );
      }

      if ((!isCashRefund || companionCreditAmount > 1e-6) &&
          originalTx.accountId != null) {
        await _autoReactivateCreditIfSettledInTxn(
          txn,
          rec,
          originalTx.accountId!,
          nowIso,
        );
      }

      await logActivityTx(
        txn,
        'مرتجع مبيعات فاتورة #$origRef: $returnAmount',
        'tx',
        '$returnTxId',
      );
    });

    return returnTxId;
  }

  Future<DateTime> _effectiveAuditNow(DatabaseExecutor ex) async {
    var maxDt = DateTime.now();
    try {
      final stRows = await ex.query(
        'settings',
        columns: const <String>['value'],
        where: "key = 'sync.lastServerTimeMs'",
        limit: 1,
      );
      if (stRows.isNotEmpty) {
        final ms = int.tryParse('${stRows.first['value'] ?? ''}'.trim()) ?? 0;
        if (ms > 0) {
          final srvDt = DateTime.fromMillisecondsSinceEpoch(ms);
          if (srvDt.isAfter(maxDt)) maxDt = srvDt;
        }
      }
      final opRows = await ex.rawQuery(
        "SELECT server_time FROM operations WHERE COALESCE(TRIM(server_time), '') != '' ORDER BY id DESC LIMIT 10",
      );
      for (final r in opRows) {
        final raw = '${r['server_time'] ?? ''}'.trim();
        DateTime? parsed;
        final asInt = int.tryParse(raw);
        if (asInt != null && asInt > 0) {
          parsed = DateTime.fromMillisecondsSinceEpoch(asInt);
        } else {
          parsed = safeParseNullableDateTime(raw);
        }
        if (parsed != null && parsed.isAfter(maxDt)) {
          maxDt = parsed;
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L5126', e, stackTrace: st);
    }
    return maxDt;
  }

  Future<int> _activeAuditLockDaysIfEnforced() async {
    final st = await settings();
    final days = int.tryParse(st['auditLockDays'] ?? '0') ?? 0;
    if (days <= 0) return 0;
    final me = await currentUser();
    if (me == null || me.role == UserRole.admin) {
      return 0;
    }
    return days;
  }

  Future<void> _ensureNotAuditLockedDate(
    DateTime? targetDate, {
    String? customMessage,
  }) async {
    if (targetDate == null) return;
    final days = await _activeAuditLockDaysIfEnforced();
    if (days <= 0) return;
    final db = await _db;
    final effectiveNow = await _effectiveAuditNow(db);
    if (effectiveNow.difference(targetDate).inDays >= days) {
      throw StateError(
        customMessage ??
            'هذا السجل أو تاريخه أقدم من $days يوماً ومقفل ضد الإنشاء والتعديل والحذف والاستعادة. يتطلب صلاحية المدير.',
      );
    }
  }

  /// القفل التاريخي للتدقيق: إعداد `auditLockDays` (0 = معطل) يمنع غير
  /// المدير من إنشاء/تعديل/حذف عملية مالية أقدم من المدة المحددة — حماية دفترية
  /// من العبث بالسجلات المُقفلة محاسبياً.
  Future<void> _ensureNotAuditLocked(int txId) async {
    final days = await _activeAuditLockDaysIfEnforced();
    if (days <= 0) return;
    final db = await _db;
    final rows = await db.query('transactions',
        columns: ['date'], where: 'id = ?', whereArgs: [txId], limit: 1);
    if (rows.isEmpty) return;
    final d = safeParseNullableDateTime(rows.first['date']);
    if (d == null) return;
    final effectiveNow = await _effectiveAuditNow(db);
    if (effectiveNow.difference(d).inDays >= days) {
      throw StateError('هذا السجل أقدم من $days يوماً ومقفل ضد التعديل والحذف. '
          'يتطلب صلاحية المدير.');
    }
  }

  Future<void> deleteTx(int id) async {
    _ensureNotVisitMode();
    await _ensureNotAuditLocked(id);
    await _ensureCan('delete_tx');
    final db = await _db;
    final nowDt = DateTime.now();
    final now = nowDt.toIso8601String();
    final rows = await db.query(
      'transactions',
      where: 'id = ?',
      whereArgs: [id],
    );
    if (rows.isEmpty) return;
    await db.transaction((txn) async {
      final actorId = await _effectiveActorUserId(executor: txn);
      final rec = SyncRecorder(
        db: txn,
        deviceId: requireDeviceId,
        workspaceId: requireWorkspaceId,
        userId: actorId,
      );
      // 1. قراءة بنود وأسطر الفاتورة الفعلية قبل الحذف لحفظها في سلة المهملات وعكس حركات مخزونها
      final itemRows = await _lineMaps(txn, id);
      final txType = OpType.fromCode('${rows.first['type'] ?? 'debit'}');
      final docKindEarly = '${rows.first['doc_kind'] ?? ''}'.trim();
      final isPurchaseReturnDoc = docKindEarly == 'purchase_return';
      // [R3-C05] منع حذف أي فاتورة بيع أو شراء لها مرتجعات نشطة مرتبطة بها.
      if (docKindEarly != 'sale_return' &&
          docKindEarly != 'sale_return_credit' &&
          docKindEarly != 'purchase_return' &&
          docKindEarly != 'sale_payment' &&
          docKindEarly != 'purchase_payment') {
        final wsEarly = requireWorkspaceId;
        final activeReturns = await txn.query(
          'transactions',
          columns: const ['id', 'reference', 'doc_kind'],
          where:
              "id != ? AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? "
              "AND COALESCE(deleted_at, '') = '' "
              "AND COALESCE(doc_kind, '') != 'sale_payment' "
              "AND COALESCE(doc_kind, '') != 'purchase_payment' "
              "AND (original_tx_id = ? OR notes LIKE ? OR notes LIKE ?)",
          whereArgs: [
            id,
            wsEarly,
            wsEarly,
            '$id',
            '%[ORIG_TX:$id]%',
            '%[ORIG_PUR_TX:$id]%',
          ],
          limit: 1,
        );
        if (activeReturns.isNotEmpty) {
          final retRef =
              '${activeReturns.first['reference'] ?? activeReturns.first['id'] ?? ''}';
          throw StateError(
            'لا يمكن حذف هذه الفاتورة لوجود مرتجع نشط مرتبط بها (#$retRef). '
            'يرجى حذف مستندات المرتجع المرتبطة أولاً.',
          );
        }
      }
      final isSaleType = !isPurchaseReturnDoc &&
          docKindEarly != 'sale_return' &&
          (txType == OpType.revenue ||
              txType == OpType.debit ||
              txType == OpType.inflow);

      // 2. [C4] عكس حركة المخزون تلقائياً بالوحدة الصغرى لإعادة الكميات المباعة فقط
      //    (لا يُعكس مخزون فاتورة حُفظت صراحةً بـ [NO_STOCK_DEDUCT])
      final txNotesEarly = '${rows.first['notes'] ?? ''}';
      if (isSaleType && itemRows.isNotEmpty) {
        final refLabel = '${rows.first['reference'] ?? ''}'.trim();
        final txWarehouseId = (rows.first['warehouse_id'] as num?)?.toInt() ??
            await _resolveDefaultWarehouseIdInTxn(txn);
        final taggedSaleMoves = await txn.query(
          'stock_moves',
          where:
              "kind = 'sale' AND (deleted_at IS NULL OR deleted_at = '') AND notes LIKE ?",
          whereArgs: ['%[#sale:$id]%'],
        );
        if (taggedSaleMoves.isNotEmpty) {
          for (final mv in taggedSaleMoves) {
            await _deleteStockMoveRowInTxn(txn, rec, mv);
          }
        } else if (!txNotesEarly.contains('[NO_STOCK_DEDUCT]')) {
          // توافق خلفي للفواتير القديمة غير الموسومة بـ [#sale:<id>]
          for (final row in itemRows) {
            final line = InvoiceLine.fromMap(row);
            if (line.itemId != null && line.quantity > 0) {
              await _applyStockMoveInTxn(
                txn,
                rec,
                StockMove(
                  itemId: line.itemId!,
                  quantity: line.baseQuantity,
                  kind: StockKind.ret,
                  unitPrice: line.normalizedUnitFactor > 1
                      ? line.unitPrice / line.normalizedUnitFactor
                      : line.unitPrice,
                  warehouseId: txWarehouseId,
                  date: nowDt,
                  createdAt: nowDt,
                  notes:
                      'عكس حركة مخزون لحذف فاتورة #${refLabel.isEmpty ? id : refLabel}',
                ),
              );
            }
          }
        }
      }

      // (PR-2) + [M2] حذف مشتريات أو مرتجعات: البحث المباشر بالوسم دون الاعتماد على حلقة itemRows
      final deletedPurchasePayments = <Map<String, Object?>>[];
      final deletedSalePayments = <Map<String, Object?>>[];
      final docKind = '${rows.first['doc_kind'] ?? ''}'.trim();
      final origIdField = '${rows.first['original_tx_id'] ?? ''}'.trim();
      if (!isSaleType) {
        if (docKind == 'purchase') {
          final seenPurMoveIds = <int>{};
          final affectedItemIds = <int>{};
          final tagged = await txn.query(
            'stock_moves',
            where:
                "kind = 'purchase' AND (deleted_at IS NULL OR deleted_at = '') AND notes LIKE ?",
            whereArgs: ['%[#pur:$id]%'],
          );
          for (final mv in tagged) {
            final mid = mv['id'] as int?;
            if (mid != null && !seenPurMoveIds.add(mid)) continue;
            final mvItemId = (mv['item_id'] as num?)?.toInt();
            if (mvItemId != null) affectedItemIds.add(mvItemId);
            await _deleteStockMoveRowInTxn(txn, rec, mv);
          }
          if (affectedItemIds.isNotEmpty) {
            await _recalculateWacForItemsInTxn(
              txn,
              rec,
              affectedItemIds,
              now: now,
            );
          }
          // حذف أي دفعة نقدية مرافقة مرتبطة بهذه الفاتورة مع حفظها في حمولة السلة
          final companionRows = await txn.query(
            'transactions',
            where:
                "doc_kind = 'purchase_payment' AND COALESCE(deleted_at, '') = '' AND notes LIKE ?",
            whereArgs: ['%[#pur_pay:$id]%'],
          );
          for (final comp in companionRows) {
            final compId = (comp['id'] as num?)?.toInt();
            if (compId == null) continue;
            deletedPurchasePayments.add(Map<String, Object?>.from(comp));
            await txn.update(
              'transactions',
              {'deleted_at': now, 'deleted_by': actorId, 'updated_at': now},
              where: 'id = ?',
              whereArgs: [compId],
            );
            await rec.record(
              entityType: EntityKind.tx,
              entityId: '$compId',
              opType: OpKind.delete_,
              payload: {...comp, 'deleted_at': now, 'updated_at': now},
            );
            await _deleteCashboxMovesForTxInTxn(
              txn,
              rec,
              compId,
              actorUserId: actorId,
            );
          }
        } else if (docKind == 'purchase_return') {
          final seenPretMoveIds = <int>{};
          final affectedPretItemIds = <int>{};
          final tagged = await txn.query(
            'stock_moves',
            where:
                "kind = 'purchase_return' AND (deleted_at IS NULL OR deleted_at = '') AND notes LIKE ?",
            whereArgs: ['%[#pret:$id]%'],
          );
          for (final mv in tagged) {
            final mid = mv['id'] as int?;
            if (mid != null && !seenPretMoveIds.add(mid)) continue;
            final mvItemId = (mv['item_id'] as num?)?.toInt();
            if (mvItemId != null) affectedPretItemIds.add(mvItemId);
            await _deleteStockMoveRowInTxn(txn, rec, mv);
          }
          if (affectedPretItemIds.isNotEmpty) {
            await _recalculateWacForItemsInTxn(
              txn,
              rec,
              affectedPretItemIds,
              now: now,
            );
          }
        } else if (docKind == 'sale_return' || origIdField.isNotEmpty) {
          final seenRetMoveIds = <int>{};
          final tagged = await txn.query(
            'stock_moves',
            where:
                "kind = 'return' AND (deleted_at IS NULL OR deleted_at = '') AND notes LIKE ?",
            whereArgs: ['%[#ret:$id]%'],
          );
          for (final mv in tagged) {
            final mid = mv['id'] as int?;
            if (mid != null && !seenRetMoveIds.add(mid)) continue;
            await _deleteStockMoveRowInTxn(txn, rec, mv);
          }
          if (docKind == 'sale_return') {
            final compCredits = await txn.query(
              'transactions',
              where:
                  "id != ? AND doc_kind = 'sale_return_credit' AND COALESCE(deleted_at, '') = '' AND notes LIKE ?",
              whereArgs: [id, '%[#ret_credit:$id]%'],
            );
            for (final comp in compCredits) {
              final compId = (comp['id'] as num?)?.toInt();
              if (compId == null) continue;
              deletedSalePayments.add(Map<String, Object?>.from(comp));
              await txn.update(
                'transactions',
                {'deleted_at': now, 'deleted_by': actorId, 'updated_at': now},
                where: 'id = ?',
                whereArgs: [compId],
              );
              await rec.record(
                entityType: EntityKind.tx,
                entityId: '$compId',
                opType: OpKind.delete_,
                payload: {...comp, 'deleted_at': now, 'updated_at': now},
              );
            }
          }
        }
      }

      // حذف الدفعة المرافقة لفاتورة البيع الجزئي (الموسومة [#sale_pay:<id>] أو القديمة المطابقة بصرامة)
      if (docKind != 'purchase' &&
          docKind != 'purchase_payment' &&
          docKind != 'sale_payment' &&
          origIdField.isEmpty) {
        final seenSalePayIds = <int>{};
        final taggedSalePayRows = await txn.query(
          'transactions',
          where:
              "id != ? AND COALESCE(deleted_at, '') = '' AND notes LIKE ?",
          whereArgs: [id, '%[#sale_pay:$id]%'],
        );
        final salePayToDelete = <Map<String, Object?>>[];
        for (final comp in taggedSalePayRows) {
          final compId = (comp['id'] as num?)?.toInt();
          if (compId != null && seenSalePayIds.add(compId)) {
            salePayToDelete.add(comp);
          }
        }

        // توافق خلفي للسجلات القديمة قبل إدخال وسم [#sale_pay:] دون المساس بأي دفعات مستقلة
        final origAccId = (rows.first['account_id'] as num?)?.toInt();
        final origCur = '${rows.first['currency'] ?? 'YER'}'.trim();
        final origDesc = '${rows.first['description'] ?? ''}'.trim();
        final origNotes = '${rows.first['notes'] ?? ''}'.trim();
        final origAmount =
            ((rows.first['amount'] as num?) ?? 0.0).toDouble();
        final origShiftId = (rows.first['shift_id'] as num?)?.toInt();
        final origCreatedDt =
            safeParseNullableDateTime(rows.first['created_at']);
        final isPartialSaleInvoice = txType == OpType.debit &&
            origAccId != null &&
            origAccId > 0 &&
            origCreatedDt != null &&
            (origDesc.startsWith('فاتورة مبيعات جزئية') ||
                origNotes.contains('طريقة الدفع: جزئي'));
        if (isPartialSaleInvoice) {
          final legacyCandidates = await txn.query(
            'transactions',
            where:
                "id != ? AND account_id = ? AND currency = ? AND type = ? "
                "AND COALESCE(deleted_at, '') = '' "
                "AND COALESCE(doc_kind, '') IN ('', 'sale_payment') "
                "AND description LIKE 'دفعة مقدمة من فاتورة مبيعات%' "
                "AND notes NOT LIKE '%[#sale_pay:%'",
            whereArgs: [id, origAccId, origCur, OpType.inflow.code],
          );
          for (final cand in legacyCandidates) {
            final compId = (cand['id'] as num?)?.toInt();
            if (compId == null || seenSalePayIds.contains(compId)) continue;
            final candCreatedDt =
                safeParseNullableDateTime(cand['created_at']);
            if (candCreatedDt == null) continue;
            final diffMs =
                candCreatedDt.difference(origCreatedDt).inMilliseconds.abs();
            if (diffMs > 5000) continue;
            final candAmt = ((cand['amount'] as num?) ?? 0.0).toDouble();
            if (candAmt <= 0 || candAmt >= origAmount) continue;
            final candShiftId = (cand['shift_id'] as num?)?.toInt();
            if (origShiftId != null &&
                candShiftId != null &&
                candShiftId != origShiftId) {
              continue;
            }
            seenSalePayIds.add(compId);
            salePayToDelete.add(cand);
          }
        }

        for (final comp in salePayToDelete) {
          final compId = (comp['id'] as num?)?.toInt();
          if (compId == null) continue;
          deletedSalePayments.add(Map<String, Object?>.from(comp));
          await txn.update(
            'transactions',
            {'deleted_at': now, 'deleted_by': actorId, 'updated_at': now},
            where: 'id = ?',
            whereArgs: [compId],
          );
          await rec.record(
            entityType: EntityKind.tx,
            entityId: '$compId',
            opType: OpKind.delete_,
            payload: {...comp, 'deleted_at': now, 'updated_at': now},
          );
          await _deleteCashboxMovesForTxInTxn(
            txn,
            rec,
            compId,
            actorUserId: actorId,
          );
        }
      }

      // 3. حذف أسطر الفاتورة من الجدول النشط بعد حفظها في حمولة سلة المهملات
      await txn.delete(
        'transaction_items',
        where: 'tx_id = ?',
        whereArgs: [id],
      );

      await txn.update(
        'transactions',
        {'deleted_at': now, 'deleted_by': actorId, 'updated_at': now},
        where: 'id = ?',
        whereArgs: [id],
      );
      await _deleteCashboxMovesForTxInTxn(
        txn,
        rec,
        id,
        actorUserId: actorId,
      );
      final updated = (await txn.query(
        'transactions',
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      ))
          .first;
      await rec.record(
        entityType: EntityKind.tx,
        entityId: '$id',
        opType: OpKind.delete_,
        payload: Map<String, Object?>.from(updated),
      );
      // [R3-C05] حذف ناعم لأي سندات نشطة مرتبطة بهذه العملية مع حفظها في السلة ومزامنتها.
      final deletedLinkedVouchers = <Map<String, Object?>>[];
      try {
        final linkedVouchers = await txn.query(
          'vouchers',
          where: "tx_id = ? AND COALESCE(deleted_at, '') = ''",
          whereArgs: [id],
        );
        for (final v in linkedVouchers) {
          final vId = (v['id'] as num?)?.toInt();
          if (vId == null) continue;
          deletedLinkedVouchers.add(Map<String, Object?>.from(v));
          await txn.update(
            'vouchers',
            {'deleted_at': now, 'deleted_by': actorId, 'updated_at': now},
            where: 'id = ?',
            whereArgs: [vId],
          );
          await rec.record(
            entityType: EntityKind.voucher,
            entityId: '$vId',
            opType: OpKind.delete_,
            payload: {
              ...v,
              'deleted_at': now,
              'deleted_by': actorId,
              'updated_at': now,
            },
          );
        }
      } catch (e) {
        debugPrint('deleteTx linked voucher cleanup warning: $e');
      }
      await txn.insert('trash', {
        'store': 'transactions',
        'payload': jsonEncode({
          'transaction': Map.from(rows.first),
          'items': itemRows,
          if (deletedPurchasePayments.isNotEmpty)
            'purchase_payments': deletedPurchasePayments,
          if (deletedSalePayments.isNotEmpty)
            'sale_payments': deletedSalePayments,
          if (deletedLinkedVouchers.isNotEmpty)
            'linked_vouchers': deletedLinkedVouchers,
        }),
        'label':
            'عملية بمبلغ ${rows.first['amount']} ${rows.first['currency']}',
        'created_at': now,
      });
    });
    await logActivity('حذف عملية', 'tx', '$id');
  }

  /// كشف العمليات المكررة — تحذير لا منع، كما في نسخة الويب.
  Future<List<Tx>> findDuplicates(Tx t) async {
    final all = await transactions(accountId: t.accountId);
    return all.where((x) {
      if (x.id == t.id) return false;
      // (سلامة الحساب) مقارنة المبالغ بتسامح لا بالمساواة المطلقة:
      // 100.1 + 0.2 = 100.30000000000001 ≠ 100.3 حسابيّاً بالفاصلة العائمة.
      if (x.type != t.type || !Fmt.sameMoney(x.amount, t.amount)) return false;
      if (x.currency != t.currency) return false;
      if (x.date.difference(t.date).inDays.abs() > 0) return false;
      return x.createdAt.difference(t.createdAt).inMilliseconds.abs() < 120000;
    }).toList();
  }

  // ==================== الأرصدة ====================

  /// رصيد حساب واحد = الافتتاحي + أثر كل العمليات.
  ///
  /// يُحسب دائمًا من السجل ولا يُخزَّن أبدًا، فلا يمكن أن يتعارض.
  /// [R3-C08] شرط موحّد لعزل العملات والتحويلات عبر balanceOf وallBalances وrecalculateCustomerBalance.
  bool _canApplyTxToAccount(Tx t, int accountId, String accCurRaw) {
    final accCur = accCurRaw.trim().toUpperCase();
    final tCur = t.currency.trim().toUpperCase();
    final sameCur = tCur.isEmpty || accCur.isEmpty || tCur == accCur;
    if (t.type != OpType.transfer) {
      return sameCur;
    }
    if (t.fromId == accountId && !sameCur) return false;
    if (t.toId == accountId && !sameCur && (!t.rate.isFinite || t.rate <= 0)) {
      return false;
    }
    return true;
  }

  Future<double> balanceOf(Account a) async {
    if (a.id == null) return a.openingBalance;
    final accCur = a.currency.trim().toUpperCase();
    final txs = await transactions(accountId: a.id);
    var bal = a.openingBalance;
    for (final t in txs) {
      if (!_canApplyTxToAccount(t, a.id!, accCur)) continue;
      final e = t.effectOn(a.id!);
      if (e != null) bal += e;
    }
    // (سلامة الحساب) تقريب نهائي حسب منازل عملة الحساب: يمنع أرصدة مثل
    // 9.99999999999998 الناتجة عن جمع الفاصلة العائمة.
    return Fmt.roundMoney(bal, await _decimalsOf(a.currency));
  }

  /// أرصدة كل الحسابات دفعة واحدة.
  ///
  /// (أداء) كان الاستعلام يقرأ **كل أعمدة** الجدول (المرفقات والصور
  /// والملاحظات) ثم يحسب الأرصدة بحلقة متداخلة (حسابات × عمليات).
  /// الآن:
  ///  ١) إسقاط الأعمدة المطلوبة للحساب فقط (لا مرفقات ولا صور).
  ///  ٢) مسار واحد: لكل عملية يُفحص مرشحوها الثلاثة (الحساب/من/إلى)
  ///     بدل المرور على كل الحسابات — نفس دالة `effectOn`، بلا أي
  ///     تكرار لمنطقها في SQL، فلا خطر انحراف الأرصدة.
  ///  ٣) تقريب نهائي حسب منازل عملة كل حساب، مع عزل صارم للعملات.
  Future<Map<int, double>> allBalances(List<Account> accounts) async {
    final db = await _db;
    final ws = requireWorkspaceId;
    final rows = await db.query(
      'transactions',
      columns: const <String>[
        'id',
        'account_id',
        'account_kind',
        'type',
        'amount',
        'currency',
        'sign',
        'from_id',
        'to_id',
        'rate',
        'date',
        'created_at',
        'updated_at',
      ],
      where:
          "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND COALESCE(deleted_at, '') = ''",
      whereArgs: [ws, ws],
    );
    final txs = rows.map(Tx.fromMap).toList();
    final wanted = <int>{
      for (final a in accounts)
        if (a.id != null) a.id!,
    };
    final curById = <int, String>{
      for (final a in accounts)
        if (a.id != null) a.id!: a.currency.trim().toUpperCase(),
    };
    final out = <int, double>{
      for (final a in accounts)
        if (a.id != null) a.id!: a.openingBalance,
    };
    for (final t in txs) {
      // مرشّحو هذه العملية فقط (ثلاثة على الأكثر) لا كل الحسابات.
      for (final id in <int?>{t.accountId, t.fromId, t.toId}) {
        if (id == null || !wanted.contains(id)) continue;
        final accCur = curById[id] ?? '';
        if (!_canApplyTxToAccount(t, id, accCur)) continue;
        final e = t.effectOn(id);
        if (e != null) out[id] = (out[id] ?? 0) + e;
      }
    }
    for (final a in accounts) {
      final id = a.id;
      if (id == null) continue;
      out[id] = Fmt.roundMoney(out[id] ?? 0, await _decimalsOf(a.currency));
    }
    return out;
  }

  // ==================== العملات ====================

  Future<List<CurrencyDef>> currencies() async {
    final db = await _db;
    // (دفعة 57) عزل بالمساحة النشطة: أسعار صرف مجموعة لا تلوّث الأخرى.
    final rows = await db.query('currencies',
        where: 'workspace_id = ?', whereArgs: [requireWorkspaceId]);
    final list = rows.isEmpty
        ? List<CurrencyDef>.from(kDefaultCurrencies)
        : rows.map(CurrencyDef.fromMap).toList();
    String defCode = 'YER';
    try {
      final st = await db.query(
        'settings',
        columns: const <String>['value'],
        where: "key = 'defaultCurrency'",
        limit: 1,
      );
      if (st.isNotEmpty) {
        final v = '${st.first['value'] ?? ''}'.trim().toUpperCase();
        if (v.isNotEmpty) defCode = v;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L5728', e, stackTrace: st);
    }
    // [POS-H2] ترتيب العملة الافتراضية للمنشأة أولاً دوماً لتفادي تضارب currencies.first.
    list.sort((a, b) {
      final aDef = a.code.trim().toUpperCase() == defCode ? 0 : 1;
      final bDef = b.code.trim().toUpperCase() == defCode ? 0 : 1;
      return aDef.compareTo(bDef);
    });
    return list;
  }

  /// [R3-H05] إرجاع العملات الأجنبية (غير الأساسية) التي لا يزال سعر صرفها
  /// الافتراضي 1.0 دون ضبط من المستخدم لتنبيه الواجهات وتفادي التحويل الصامت 1:1.
  Future<List<CurrencyDef>> unconfiguredForeignCurrencies() async {
    final list = await currencies();
    if (list.isEmpty) return const <CurrencyDef>[];
    final defCode = (await getSetting('defaultCurrency') ?? 'YER')
        .trim()
        .toUpperCase();
    return list.where((c) {
      final code = c.code.trim().toUpperCase();
      if (code.isEmpty || code == defCode) return false;
      return !c.rate.isFinite || c.rate <= 0 || c.rate == 1.0;
    }).toList(growable: false);
  }

  /// منازل العملة العشرية مخزّنة مؤقتاً — تُستخدم لتقريب الأرصدة المجمّعة
  /// دون استعلام لكل حساب (كان `allBalances` يعيد قراءة الجدول كاملاً).
  /// تُصفَّر عند أي تغيير على جدول العملات.
  Map<String, int>? _decimalsCache;

  Future<int> _decimalsOf(String code) async {
    final cache = _decimalsCache ??= <String, int>{
      for (final c in await currencies())
        c.code.trim().toUpperCase(): c.decimal,
    };
    return cache[code.trim().toUpperCase()] ?? 2;
  }

  Future<void> saveCurrency(CurrencyDef c, {double rate = 1}) async {
    _ensureNotVisitMode();
    await _ensureCan('manage_currencies');
    // (سلامة الحساب) سعر صرف غير منتهٍ وموجب حصراً: الصفر يُنتج قسمة على
    // صفر، والسالب يُعكس إشارة التحويل، و NaN/Infinity يفسد كل المبالغ
    // اللاحقة بصمت.
    if (!rate.isFinite || rate <= 0) {
      throw ArgumentError.value(rate, 'rate',
          'سعر الصرف يجب أن يكون رقماً موجباً ومنتهياً (أكبر من الصفر).');
    }
    if (c.decimal < 0 || c.decimal > 6) {
      throw ArgumentError.value(
          c.decimal, 'decimal', 'منازل العملة العشرية يجب أن تكون بين 0 و 6.');
    }
    _decimalsCache = null;
    final db = await _db;
    final payload = {
      ...c.toMap(),
      'rate': rate,
      // (دفعة 57) المفتاح المركّب (code, workspace_id) — ختم المساحة.
      'workspace_id': requireWorkspaceId,
    };
    // (W-1 ذرّية) الصف وعملية المزامنة في معاملة واحدة.
    await db.transaction((txn) async {
      final existingCur = await txn.query(
        'currencies',
        columns: const ['code'],
        where: 'code = ? AND workspace_id = ?',
        whereArgs: [c.code, requireWorkspaceId],
        limit: 1,
      );
      if (existingCur.isNotEmpty) {
        final curUpdate = Map<String, Object?>.from(payload)
          ..remove('code')
          ..remove('workspace_id');
        await txn.update(
          'currencies',
          curUpdate,
          where: 'code = ? AND workspace_id = ?',
          whereArgs: [c.code, requireWorkspaceId],
        );
      } else {
        await txn.insert('currencies', payload);
      }
      await queueOperation(
        entityType: EntityKind.currency,
        entityId: c.code,
        opType: OpKind.update,
        payload: payload,
        executor: txn,
      );
    });
  }

  /// [FIN-H1] تغيير العملة الأساسية للمنشأة ذرياً مع تطبيع أسعار الصرف لبقية العملات ومزامنة الإعداد.
  Future<void> switchDefaultCurrency(String code) async {
    _ensureNotVisitMode();
    await _ensureCan('manage_currencies');
    final normCode = code.trim().toUpperCase();
    if (normCode.isEmpty) return;
    _decimalsCache = null;
    final db = await _db;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'currencies',
        where: 'workspace_id = ?',
        whereArgs: [requireWorkspaceId],
      );
      double baseFactor = 1.0;
      for (final r in rows) {
        if ('${r['code'] ?? ''}'.trim().toUpperCase() == normCode) {
          final rawRate = (r['rate'] as num?)?.toDouble() ?? 1.0;
          if (rawRate.isFinite && rawRate > 0) baseFactor = rawRate;
          break;
        }
      }
      if (!baseFactor.isFinite || baseFactor <= 0) baseFactor = 1.0;

      for (final r in rows) {
        final curCode = '${r['code'] ?? ''}'.trim();
        if (curCode.isEmpty) continue;
        final isNewDefault = curCode.toUpperCase() == normCode;
        final oldRate = (r['rate'] as num?)?.toDouble() ?? 1.0;
        final normalizedRate = isNewDefault
            ? 1.0
            : ((oldRate.isFinite && oldRate > 0 ? oldRate : 1.0) / baseFactor);
        final payload = <String, Object?>{
          ...r,
          'rate': normalizedRate,
          'workspace_id': requireWorkspaceId,
        };
        final existingCur = await txn.query(
          'currencies',
          columns: const ['code'],
          where: 'code = ? AND workspace_id = ?',
          whereArgs: [curCode, requireWorkspaceId],
          limit: 1,
        );
        if (existingCur.isNotEmpty) {
          final curUpdate = Map<String, Object?>.from(payload)
            ..remove('code')
            ..remove('workspace_id');
          await txn.update(
            'currencies',
            curUpdate,
            where: 'code = ? AND workspace_id = ?',
            whereArgs: [curCode, requireWorkspaceId],
          );
        } else {
          await txn.insert('currencies', payload);
        }
        await queueOperation(
          entityType: EntityKind.currency,
          entityId: curCode,
          opType: OpKind.update,
          payload: payload,
          executor: txn,
        );
      }

      await txn.insert(
        'settings',
        {'key': 'defaultCurrency', 'value': normCode},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await queueOperation(
        entityType: EntityKind.setting,
        entityId: 'defaultCurrency',
        opType: OpKind.settings,
        payload: {'key': 'defaultCurrency', 'value': normCode},
        executor: txn,
      );
    });
  }

  Future<void> deleteCurrency(String code) async {
    _ensureNotVisitMode();
    await _ensureCan('manage_currencies');
    _decimalsCache = null;
    final db = await _db;
    final normCode = code.trim().toUpperCase();
    // (F7-9) منع حذف عملة مرتبطة بحسابات أو عمليات نشطة
    final usedInAccounts = await db.query(
      'accounts',
      columns: ['id'],
      where: "UPPER(TRIM(currency)) = ? AND COALESCE(deleted_at, '') = ''",
      whereArgs: [normCode],
      limit: 1,
    );
    if (usedInAccounts.isNotEmpty) {
      throw StateError('لا يمكن حذف العملة ($code) لوجود حسابات نشطة مرتبطة بها.');
    }
    final usedInTx = await db.query(
      'transactions',
      columns: ['id'],
      where: "UPPER(TRIM(currency)) = ? AND COALESCE(deleted_at, '') = ''",
      whereArgs: [normCode],
      limit: 1,
    );
    if (usedInTx.isNotEmpty) {
      throw StateError('لا يمكن حذف العملة ($code) لوجود عمليات مالية مسجلة بها.');
    }
    // (W-1 ذرّية) الحذف وعملية المزامنة في معاملة واحدة.
    await db.transaction((txn) async {
      await txn.delete('currencies',
          where: 'code = ? AND workspace_id = ?',
          whereArgs: [code, requireWorkspaceId]);
      await queueOperation(
        entityType: EntityKind.currency,
        entityId: code,
        opType: OpKind.delete_,
        payload: {'code': code},
        executor: txn,
      );
    });
  }

  /// تعيين رمز مشرف نقطة البيع (POS Master PIN) مشفراً بملح عشوائي (v2$) ومزامنته.
  Future<void> setPosMasterPin(String pin) async {
    _ensureNotVisitMode();
    if (!await isWorkspaceOwner() && !await can('manage_users')) {
      throw StateError('تعيين رمز مشرف نقطة البيع متاح للمدير فقط.');
    }
    final clean = pin.trim();
    if (clean.isEmpty) {
      await setSyncedSetting('pos.master_pin', '');
      return;
    }
    if (clean.length < 4) {
      throw ArgumentError('يجب أن يتكون رمز المشرف من 4 أرقام على الأقل.');
    }
    final hashed = Security.hash(clean);
    await setSyncedSetting('pos.master_pin', hashed);
  }

  /// (F7-1) التحقق الآمن من رمز مشرف نقطة البيع (POS Master PIN) بدون أي رمز افتراضي ثابت.
  /// يدعم الصيغة المملّحة (v2$) والتوافق الخلفي مع القيم النصية القديمة مع ترقيتها تلقائياً عند المالك.
  Future<bool> verifyPosMasterPin(String candidatePin) async {
    final entered = candidatePin.trim();
    if (entered.isEmpty) return false;
    final stored = (await getSetting('pos.master_pin') ?? '').trim();
    if (stored.isEmpty) return false;
    if (stored.startsWith('v2\$')) {
      return Security.verify(entered, stored);
    }
    final legacyMatched = Security.constantTimeEquals(entered, stored);
    if (legacyMatched) {
      try {
        if (await isWorkspaceOwner()) {
          await setSyncedSetting('pos.master_pin', Security.hash(entered));
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L5977', e, stackTrace: st);
      }
    }
    return legacyMatched;
  }

  // ==================== الإعدادات ====================

  Future<Map<String, String>> settings() async {
    final db = await _db;
    final rows = await db.query('settings');
    return {for (final r in rows) r['key'] as String: r['value'] as String};
  }

  Future<String?> getSetting(String key) async {
    final db = await _db;
    final rows = await db.query(
      'settings',
      columns: ['value'],
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return rows.first['value'] as String?;
  }

  static const Set<String> _visitModeSafeLocalSettings = <String>{
    'theme',
    'language',
    'bigText',
    'sfxMute',
    'sfxSound',
    'sfxHaptic',
    'hideBalances',
    'first_use_at',
  };

  Future<void> setSetting(String key, String value) async {
    if (isVisitMode && !_visitModeSafeLocalSettings.contains(key)) {
      _ensureNotVisitMode();
    }
    if (key.startsWith('rate_')) {
      await _ensureCan('manage_currencies');
    }
    final db = await _db;
    await db.insert(
        'settings',
        {
          'key': key,
          'value': value,
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
    if (key == 'biometric' || key == 'autoLock') {
      try {
        final prefs = await SharedPreferences.getInstance();
        if (key == 'biometric') {
          await prefs.setBool(Security.kPrefBiometricMirror, value == '1');
        } else {
          await prefs.setBool(Security.kPrefAutoLockMirror, value == '1');
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L6037', e, stackTrace: st);
      }
    }
  }

  /// (2026-09-22) إعداد متزامن: يُكتب محلياً ويُصعَّد كعملية إعدادات
  /// (EntityKind.setting) فينتقل لكل أجهزة المجموعة عبر السحابة —
  /// يُستخدم لهوية المؤسسة المشتركة (أيقونة المؤسسة) التي يراها
  /// الأعضاء كما يراها المدير دون أن يملكو تعديلها.
  Future<void> setSyncedSetting(String key, String value) async {
    _ensureNotVisitMode();
    // (W-1 ذرّية) الإعداد وعملية مزامنته في معاملة واحدة — ينجحان معاً
    // أو يفشلان معاً: لا انحراف صامت بإعداد محلي لا يصل بقية الأجهزة.
    final db = await _db;
    try {
      await db.transaction((txn) async {
        await txn.insert(
          'settings',
          {'key': key, 'value': value},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        await queueOperation(
          entityType: EntityKind.setting,
          entityId: key,
          opType: OpKind.settings,
          payload: {'key': key, 'value': value},
          executor: txn,
        );
      });
    } catch (e, st) {
      // فشل التسجيل كلياً (حمولة ضخمة مثلاً) — لا يُكتب المحلي أيضاً.
      DiagnosticLogger.instance.recordError('repo.c1', e, stackTrace: st);
    }
  }

  // ============ إدارة تصنيفات الحسابات المخصصة (account.customCategories) ============

  List<String> _decodeCustomAccountCategories(String? raw) {
    final trimmed = (raw ?? '').trim();
    if (trimmed.isEmpty) return <String>[];
    final out = <String>[];
    final seenLower = <String>{};
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is List) {
        for (final e in decoded) {
          final s = '$e'.trim();
          final norm = s.toLowerCase();
          if (s.isNotEmpty && seenLower.add(norm)) {
            out.add(s);
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L6088', e, stackTrace: st);
    }
    return out;
  }

  /// عدد الحسابات المرتبطة حالياً بكل تصنيف مخصص (غير المحذوفة).
  Future<Map<String, int>> accountCategoryCounts() async {
    final db = await _db;
    final rows = await db.rawQuery('''
      SELECT TRIM(COALESCE(category, '')) AS cat, COUNT(*) AS cnt
      FROM accounts
      WHERE COALESCE(deleted_at, '') = ''
        AND TRIM(COALESCE(category, '')) != ''
        AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?
      GROUP BY TRIM(COALESCE(category, ''))
    ''', [requireWorkspaceId, requireWorkspaceId]);
    final map = <String, int>{};
    for (final r in rows) {
      final c = '${r['cat'] ?? ''}'.trim();
      if (c.isNotEmpty) {
        map[c] = (r['cnt'] as num?)?.toInt() ?? 0;
      }
    }
    return map;
  }

  /// إضافة تصنيف حسابات مخصص مع منع التكرار غير الحساس للمسافات/الحالة.
  Future<bool> addAccountCategory(String name) async {
    _ensureNotVisitMode();
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw StateError('أدخل اسم التصنيف أولاً.');
    }
    final db = await _db;
    var added = false;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'settings',
        columns: ['value'],
        where: "key = 'account.customCategories'",
        limit: 1,
      );
      final existing = _decodeCustomAccountCategories(
        rows.isNotEmpty ? '${rows.first['value'] ?? ''}' : null,
      );
      final norm = trimmed.toLowerCase();
      if (existing.any((c) => c.trim().toLowerCase() == norm)) {
        return;
      }
      existing.add(trimmed);
      final encoded = jsonEncode(existing);
      await txn.insert(
        'settings',
        {'key': 'account.customCategories', 'value': encoded},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await queueOperation(
        entityType: EntityKind.setting,
        entityId: 'account.customCategories',
        opType: OpKind.settings,
        payload: {'key': 'account.customCategories', 'value': encoded},
        executor: txn,
      );
      added = true;
    });
    return added;
  }

  /// إعادة تسمية تصنيف حسابات مخصص وتحديث جميع الحسابات المرتبطة داخل معاملة ذرية.
  Future<int> renameAccountCategory(String oldName, String newName) async {
    _ensureNotVisitMode();
    final oldTrim = oldName.trim();
    final newTrim = newName.trim();
    if (oldTrim.isEmpty) {
      throw StateError('التصنيف الأصلي غير صالح.');
    }
    if (newTrim.isEmpty) {
      throw StateError('أدخل الاسم الجديد للتصنيف.');
    }
    final db = await _db;
    var affected = 0;
    final nowIso = DateTime.now().toIso8601String();
    await db.transaction((txn) async {
      final actorId = await _effectiveActorUserId(executor: txn);
      final rec = SyncRecorder(
        db: txn,
        deviceId: requireDeviceId,
        workspaceId: requireWorkspaceId,
        userId: actorId,
      );
      final stRows = await txn.query(
        'settings',
        columns: ['value'],
        where: "key = 'account.customCategories'",
        limit: 1,
      );
      final existing = _decodeCustomAccountCategories(
        stRows.isNotEmpty ? '${stRows.first['value'] ?? ''}' : null,
      );
      final oldNorm = oldTrim.toLowerCase();
      final newNorm = newTrim.toLowerCase();
      if (oldNorm != newNorm &&
          existing.any((c) => c.trim().toLowerCase() == newNorm)) {
        throw StateError('يوجد تصنيف آخر بنفس الاسم «$newTrim».');
      }

      final updated = <String>[];
      var found = false;
      final seenLower = <String>{};
      for (final c in existing) {
        if (c.trim().toLowerCase() == oldNorm) {
          found = true;
          if (seenLower.add(newNorm)) updated.add(newTrim);
        } else {
          if (seenLower.add(c.trim().toLowerCase())) updated.add(c);
        }
      }
      if (!found && seenLower.add(newNorm)) {
        updated.add(newTrim);
      }

      final encoded = jsonEncode(updated);
      await txn.insert(
        'settings',
        {'key': 'account.customCategories', 'value': encoded},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await queueOperation(
        entityType: EntityKind.setting,
        entityId: 'account.customCategories',
        opType: OpKind.settings,
        payload: {'key': 'account.customCategories', 'value': encoded},
        executor: txn,
      );

      final accRows = await txn.query(
        'accounts',
        where:
            "LOWER(TRIM(COALESCE(category, ''))) = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [oldNorm],
      );
      for (final a in accRows) {
        final aid = a['id'];
        if (aid == null) continue;
        await txn.update(
          'accounts',
          {'category': newTrim, 'updated_at': nowIso},
          where: 'id = ?',
          whereArgs: [aid],
        );
        final payload = Map<String, Object?>.from(a)
          ..['category'] = newTrim
          ..['updated_at'] = nowIso;
        await rec.record(
          entityType: EntityKind.account,
          entityId: '$aid',
          opType: OpKind.update,
          payload: payload,
        );
        affected++;
      }

      await logActivityTx(
        txn,
        'إعادة تسمية تصنيف الحسابات «$oldTrim» إلى «$newTrim» ($affected حساب)',
        'setting',
        'account.customCategories',
      );
    });
    return affected;
  }

  /// حذف تصنيف حسابات مخصص مع فك ارتباط الحسابات أو نقلها إلى تصنيف بديل دون حذف أي حساب.
  Future<int> deleteAccountCategory(
    String name, {
    String? moveToCategory,
  }) async {
    _ensureNotVisitMode();
    final targetTrim = name.trim();
    if (targetTrim.isEmpty) {
      throw StateError('اسم التصنيف غير صالح.');
    }
    final replacement = (moveToCategory ?? '').trim();
    if (replacement.isNotEmpty &&
        replacement.toLowerCase() == targetTrim.toLowerCase()) {
      throw StateError('لا يمكن نقل الحسابات إلى نفس التصنيف المحذوف.');
    }
    final db = await _db;
    var affected = 0;
    final nowIso = DateTime.now().toIso8601String();
    await db.transaction((txn) async {
      final actorId = await _effectiveActorUserId(executor: txn);
      final rec = SyncRecorder(
        db: txn,
        deviceId: requireDeviceId,
        workspaceId: requireWorkspaceId,
        userId: actorId,
      );
      final stRows = await txn.query(
        'settings',
        columns: ['value'],
        where: "key = 'account.customCategories'",
        limit: 1,
      );
      final existing = _decodeCustomAccountCategories(
        stRows.isNotEmpty ? '${stRows.first['value'] ?? ''}' : null,
      );
      final targetNorm = targetTrim.toLowerCase();
      final updated = existing
          .where((c) => c.trim().toLowerCase() != targetNorm)
          .toList();
      if (replacement.isNotEmpty &&
          !updated.any(
            (c) => c.trim().toLowerCase() == replacement.toLowerCase(),
          )) {
        updated.add(replacement);
      }

      final encoded = jsonEncode(updated);
      await txn.insert(
        'settings',
        {'key': 'account.customCategories', 'value': encoded},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await queueOperation(
        entityType: EntityKind.setting,
        entityId: 'account.customCategories',
        opType: OpKind.settings,
        payload: {'key': 'account.customCategories', 'value': encoded},
        executor: txn,
      );

      final accRows = await txn.query(
        'accounts',
        where:
            "LOWER(TRIM(COALESCE(category, ''))) = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [targetNorm],
      );
      for (final a in accRows) {
        final aid = a['id'];
        if (aid == null) continue;
        await txn.update(
          'accounts',
          {'category': replacement, 'updated_at': nowIso},
          where: 'id = ?',
          whereArgs: [aid],
        );
        final payload = Map<String, Object?>.from(a)
          ..['category'] = replacement
          ..['updated_at'] = nowIso;
        await rec.record(
          entityType: EntityKind.account,
          entityId: '$aid',
          opType: OpKind.update,
          payload: payload,
        );
        affected++;
      }

      final desc = replacement.isEmpty
          ? 'حذف تصنيف الحسابات «$targetTrim» وفك ارتباط $affected حساب'
          : 'حذف تصنيف الحسابات «$targetTrim» ونقل $affected حساب إلى «$replacement»';
      await logActivityTx(
        txn,
        desc,
        'setting',
        'account.customCategories',
      );
    });
    return affected;
  }

  // ============ (3.70) نمط الحساب: فردي / مؤسسة (المرحلة 3) ============

  static const accountModeKey = 'account.type';
  static const accountEmailKey = 'account.email';

  /// الحساب الفردي يعمل محلياً بالكامل على SQLite: بلا شبكة، بلا طابور
  /// مزامنة — مع نسخ احتياطي تلقائي مجدول ووجهة Drive مجانية دائمة.
  Future<bool> isIndividualAccount() async =>
      isLocalStandaloneAccountType((await settings())[accountModeKey]);

  Future<void> setAccountMode({required bool individual}) async {
    _ensureNotVisitMode();
    await setSetting(accountModeKey, individual ? 'individual' : 'enterprise');
  }

  // ============ (3.70) الصلاحيات المحلية RBAC — user_permissions ============
  // الملكية والصلاحيات تُنسب حصراً إلى store_id + user_email — لا بصمة
  // جهاز ولا معرّف عتاد. الفحص محلي فوري، والتعديل يُصعد عبر sync_queue.

  Future<List<Map<String, Object?>>> userPermissions() async {
    final db = await _db;
    return db.query('user_permissions', orderBy: 'user_email');
  }

  /// إنشاء/تحديث صف صلاحيات بمفتاح البريد + تصعيده للطابور تلقائياً.
  Future<void> upsertUserPermission({
    required String email,
    String role = '',
    int? userId,
    bool canDiscount = false,
    bool canDeleteTx = false,
    bool canViewReports = false,
    bool canManageItems = false,
    bool isActive = true,
    bool sync = true,
    DatabaseExecutor? executor,
  }) async {
    final em = email.trim().toLowerCase();
    if (em.isEmpty) return;
    final row = <String, Object?>{
      'user_email': em,
      'store_id': requireWorkspaceId,
      'role': role.isEmpty ? 'cashier' : role,
      if (userId != null) 'user_id': userId,
      'can_discount': canDiscount ? 1 : 0,
      'can_delete_tx': canDeleteTx ? 1 : 0,
      'can_view_reports': canViewReports ? 1 : 0,
      'can_manage_items': canManageItems ? 1 : 0,
      'is_active': isActive ? 1 : 0,
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    };
    Future<void> run(DatabaseExecutor ex) async {
      await ex.insert('user_permissions', row,
          conflictAlgorithm: ConflictAlgorithm.replace);
      if (sync) {
        await queueOperation(
          entityType: EntityKind.userPermission,
          entityId: em,
          opType: OpKind.update,
          payload: row,
          executor: ex,
        );
      }
    }

    if (executor != null) {
      await run(executor);
    } else {
      final rawDb = await _db;
      await rawDb.transaction((txn) => run(txn));
    }
  }

  /// الصلاحيات النافذة للمستخدم الحالي — محلياً دون أي شبكة:
  /// - في وضع العضو: تتقيّد حصراً بالصلاحيات الممنوحة للجهاز من قِبل المدير (لا تجاوز).
  /// - في وضع المالك/المستقل: تتبع دور وصلاحيات المستخدم الفعّال المختار على الجهاز.
  Future<EffectivePermissions> effectivePermissions() async {
    try {
      final mode = await workspaceMode();
      final isOwner = await isWorkspaceOwner();

      // في وضع العضو: السقف الصارم هو المستخدم/الصلاحيات الممنوحة لهذا الجهاز من المدير،
      // مع تقاطعها دائماً مع صلاحيات المشغّل المختار على الجهاز (أو الزائر) لمنع التصعيد.
      if (mode == 'member' && !isOwner) {
        final ceiling = await deviceAssignedUser();
        if (ceiling == null || !ceiling.active) {
          return EffectivePermissions.none('');
        }
        final st = await settings();
        final settingEmail = (st[accountEmailKey] ?? '').trim().toLowerCase();
        final userEmail = ceiling.email.trim().toLowerCase();
        final email = userEmail.isNotEmpty
            ? userEmail
            : (settingEmail.isNotEmpty
                ? settingEmail
                : 'user_${ceiling.id ?? 0}@local');

        late final EffectivePermissions ceilingPerms;
        if (ceiling.role == UserRole.agent) {
          ceilingPerms = EffectivePermissions.full(email);
        } else {
          final db = await _db;
          final rows = await db.query(
            'user_permissions',
            where:
                'user_email = ? OR user_email = ? OR (user_id IS NOT NULL AND user_id = ?)',
            whereArgs: [userEmail, settingEmail, ceiling.id ?? -1],
            orderBy: 'updated_at DESC',
            limit: 1,
          );
          if (rows.isNotEmpty) {
            ceilingPerms = EffectivePermissions.fromRow(rows.first);
          } else {
            final csv = ceiling.permissions.entries
                .where((e) => e.value)
                .map((e) => e.key)
                .join(',');
            ceilingPerms = deriveFromRolePerms(email, ceiling.role.code, csv);
          }
        }

        final opUser = await currentUser();
        if (opUser == null || !opUser.active) {
          return EffectivePermissions.none('');
        }
        if (opUser.id != null && ceiling.id != null && opUser.id == ceiling.id) {
          return ceilingPerms;
        }
        final opCsv = <String>{
          ...opUser.permissions.entries.where((e) => e.value).map((e) => e.key),
          if (opUser.canApplyDiscount) 'can_discount',
        }.join(',');
        final opPerms = deriveFromRolePerms(
          opUser.email.trim().isNotEmpty ? opUser.email.trim().toLowerCase() : email,
          opUser.role.code,
          opCsv,
        );
        return ceilingPerms.intersect(opPerms);
      }

      final me = await currentUser();
      if (me == null || !me.active) {
        return EffectivePermissions.none('');
      }

      final st = await settings();
      final settingEmail = (st[accountEmailKey] ?? '').trim().toLowerCase();
      final userEmail = me.email.trim().toLowerCase();
      final email = userEmail.isNotEmpty
          ? userEmail
          : (settingEmail.isNotEmpty ? settingEmail : 'user_${me.id ?? 0}@local');

      // المدير والوكيل يملكون كافة الصلاحيات دائماً وأبداً
      if (me.role == UserRole.admin || me.role == UserRole.agent) {
        if (me.role == UserRole.admin) {
          await ensureSelfPermissionRow(roleCode: 'admin');
        }
        return EffectivePermissions.full(email);
      }

      // البحث في جدول user_permissions ببريد المستخدم أو المعرف (و ببريد الإعدادات فقط إن لم يكن الجهاز للمالك)
      final db = await _db;
      final isOwnerDev = await isWorkspaceOwner();
      final whereParts = <String>[];
      final whereArgs = <Object?>[];
      if (userEmail.isNotEmpty) {
        whereParts.add('user_email = ?');
        whereArgs.add(userEmail);
      } else if (!isOwnerDev && settingEmail.isNotEmpty) {
        whereParts.add('user_email = ?');
        whereArgs.add(settingEmail);
      }
      if (me.id != null) {
        whereParts.add('(user_id IS NOT NULL AND user_id = ?)');
        whereArgs.add(me.id);
      }
      if (whereParts.isNotEmpty) {
        final rows = await db.query(
          'user_permissions',
          where: whereParts.join(' OR '),
          whereArgs: whereArgs,
          orderBy: 'updated_at DESC',
          limit: 1,
        );
        if (rows.isNotEmpty) {
          return EffectivePermissions.fromRow(rows.first);
        }
      }

      // عند تبديل المشغّل على جهاز المالك إلى موظف (كاشير/محاسب/إدخال/عرض):
      // نلتزم بدوره وصلاحياته الفعلية دون منح صلاحيات المدير له.
      final csv = me.permissions.entries
          .where((e) => e.value)
          .map((e) => e.key)
          .join(',');
      return deriveFromRolePerms(email, me.role.code, csv);
    } catch (_) {
      return EffectivePermissions.none('');
    }
  }

  /// يملأ بريد الحساب السحابي في صف صاحب الحساب الأساسي (`is_me = 1` أو مستخدم
  /// الجهاز المعين في وضع العضو) ويبثّه للأجهزة، دون المساس بأي مشغّل محلي ثانٍ.
  Future<void> ensureSelfUserEmail() async {
    try {
      final st = await settings();
      final em = (st[accountEmailKey] ?? '').trim();
      if (em.isEmpty) return;
      final db = await _db;
      final mode = await workspaceMode();
      final isOwner = await isWorkspaceOwner();
      List<Map<String, Object?>> rows = const [];

      if (mode == 'member' && !isOwner) {
        final assigned = await deviceAssignedUser();
        if (assigned?.id != null && assigned!.role != UserRole.admin) {
          rows = await db.query(
            'users',
            where: "id = ? AND COALESCE(deleted_at,'') = ''",
            whereArgs: [assigned.id],
            limit: 1,
          );
        }
        if (rows.isEmpty) {
          rows = await db.query(
            'users',
            where: "is_me = 1 AND role <> 'admin' AND COALESCE(deleted_at,'') = ''",
            orderBy: 'id ASC',
            limit: 1,
          );
        }
      } else {
        rows = await db.query(
          'users',
          where: "is_me = 1 AND COALESCE(deleted_at,'') = ''",
          orderBy: "CASE WHEN role = 'admin' THEN 0 ELSE 1 END, id ASC",
          limit: 1,
        );
      }

      if (rows.isEmpty) return;
      final seatRow = rows.first;
      final uid = (seatRow['id'] as num?)?.toInt();
      if (uid == null) return;
      if ('${seatRow['email'] ?? ''}'.trim().isNotEmpty) return;
      final now = DateTime.now().toIso8601String();
      await db.update('users', {'email': em, 'updated_at': now},
          where: 'id = ?', whereArgs: [uid]);
      // (Note #4) أجهزة الأعضاء غير المالكين تحدّث البريد محلياً فقط دون بث تعديل
      // سيادي على جدول `users` في السحابة حتى لا تُحجز العملية في الحجر الصحي.
      if (!isOwner) return;
      if (!await isWorkspaceOwner()) {
        throw StateError('تعديل المستخدمين محصور بالمالك فقط.');
      }
      final urow =
          await db.query('users', where: 'id = ?', whereArgs: [uid], limit: 1);
      if (urow.isEmpty) return;
      await queueOperation(
        entityType: EntityKind.user,
        entityId: '$uid',
        opType: OpKind.update,
        payload: Map<String, Object?>.from(urow.first),
      );
    } catch (e) {
      DiagnosticLogger.instance.recordError('repository.ensure_self_user_email', e);
    }
  }

  /// ترقية عضو إلى «وكيل المدير» (Deputy) — يملك الصلاحيات التشغيلية
  /// والتقارير أثناء غياب المالك، بدون إدارة الأجهزة أو قبول الأعضاء أو الدعوات.
  Future<void> promoteToDeputy(
    String email, {
    int? userId,
    String? deviceId,
  }) async {
    await _ensureOwnerDeviceForManagement();
    final em = email.trim().toLowerCase();
    final isOwnerNow = await isWorkspaceOwner();
    final db = await _db;
    final st = await settings();
    final wsRows = await db.query(
      'workspaces',
      columns: ['owner_email'],
      where: 'id = ?',
      whereArgs: [requireWorkspaceId],
      limit: 1,
    );
    final ownerEmail = ((wsRows.isNotEmpty ? wsRows.first['owner_email'] : null) ??
            st['account.email'] ??
            st['email'] ??
            '')
        .toString()
        .trim()
        .toLowerCase();
    final coOwners = await coOwnerDeviceIds();
    final cleanDevId = (deviceId ?? '').trim();
    if (cleanDevId.isNotEmpty) {
      if (cleanDevId == _deviceId || coOwners.contains(cleanDevId)) {
        throw StateError('لا يمكن وضع جهاز المدير أو أي جهاز مرتبط بحساب المدير كوكيل.');
      }
      final targetDev = await db.query(
        'devices',
        columns: ['is_owner'],
        where: 'id = ?',
        whereArgs: [cleanDevId],
        limit: 1,
      );
      if (targetDev.isNotEmpty &&
          ((targetDev.first['is_owner'] as num?)?.toInt() ?? 0) == 1) {
        throw StateError('لا يمكن وضع جهاز المالك كوكيل.');
      }
    }
    if (em.isNotEmpty && ownerEmail.isNotEmpty && em == ownerEmail) {
      throw StateError('لا يمكن وضع حساب المالك كوكيل.');
    }
    final fullPerms = defaultPerms(UserRole.agent)
        .entries
        .where((e) => e.value)
        .map((e) => e.key)
        .toSet();
    final sortedFullList = fullPerms.toList()..sort();
    final full = sortedFullList.join(',');

    int? resolvedUid = userId;
    if (cleanDevId.isNotEmpty) {
      await setDevicePermissions(
        cleanDevId,
        UserRole.agent,
        fullPerms,
      );
      final updatedDev = await db.query(
        'devices',
        columns: ['user_id'],
        where: 'id = ?',
        whereArgs: [cleanDevId],
        limit: 1,
      );
      if (updatedDev.isNotEmpty) {
        final devUid = (updatedDev.first['user_id'] as num?)?.toInt();
        if (devUid != null) {
          resolvedUid = devUid;
        }
      }
    }

    List<Map<String, Object?>> rows = const [];
    if (resolvedUid != null) {
      rows = await db.query('users',
          where: 'id = ?', whereArgs: [resolvedUid], limit: 1);
    }
    if (rows.isEmpty && em.isNotEmpty) {
      rows = await db.query('users',
          where: 'LOWER(email) = ?', whereArgs: [em], limit: 1);
    }
    if (rows.isNotEmpty) {
      final isMeRow = ((rows.first['is_me'] as num?)?.toInt() ?? 0) == 1;
      final roleRow = '${rows.first['role'] ?? ''}'.trim();
      final rowEmail = '${rows.first['email'] ?? ''}'.trim().toLowerCase();
      if (isMeRow ||
          roleRow == UserRole.admin.code ||
          (rowEmail.isNotEmpty && ownerEmail.isNotEmpty && rowEmail == ownerEmail)) {
        throw StateError('لا يمكن خفض رتبة المدير العام إلى وكيل.');
      }
      final uid = rows.first['id'] as int?;
      resolvedUid = uid ?? resolvedUid;
      // (W-1 ذرّية) الترقية وقراءة الرجوع وعملية المزامنة في معاملة
      // واحدة — لا يُرفع دور محلياً بينما بقية الأجهزة لا تعلم.
      await db.transaction((txn) async {
        final now = DateTime.now().toIso8601String();
        await txn.update(
            'users',
            {
              'role': UserRole.agent.code,
              'permissions': full,
              'active': 1,
              'updated_at': now,
            },
            where: 'id = ?',
            whereArgs: [uid]);
        if (uid != null) {
          await txn.update(
            'devices',
            {'updated_at': now},
            where: 'user_id = ?',
            whereArgs: [uid],
          );
        }
        final urow = await txn.query('users',
            where: 'id = ?', whereArgs: [uid], limit: 1);
        if (urow.isNotEmpty && isOwnerNow) {
          await queueOperation(
            entityType: EntityKind.user,
            entityId: '$uid',
            opType: OpKind.update,
            payload: Map<String, Object?>.from(urow.first),
            executor: txn,
          );
        }
      });
    }
    final permEmail = em.isNotEmpty
        ? em
        : (resolvedUid != null
            ? 'user_$resolvedUid@$requireWorkspaceId.local'
            : '');
    if (permEmail.isNotEmpty) {
      await upsertUserPermission(
        email: permEmail,
        role: UserRole.agent.code,
        userId: resolvedUid,
        canDiscount: true,
        canDeleteTx: true,
        canViewReports: true,
        canManageItems: true,
      );
    }
  }

  // ==================== سجل النشاط ====================

  Future<String> _resolveActorName(DatabaseExecutor db) async {
    try {
      int? opId = _activeOperatorUserId;
      if (opId == null) {
        final opMeta = await db.query(
          'sync_meta',
          columns: ['value'],
          where: 'key = ?',
          whereArgs: [_kActiveOperatorMetaKey],
          limit: 1,
        );
        if (opMeta.isNotEmpty) {
          opId = int.tryParse('${opMeta.first['value'] ?? ''}'.trim());
        }
      }
      if (opId != null && opId > 0) {
        final opRows = await db.query(
          'users',
          columns: ['name', 'active'],
          where: "id = ? AND COALESCE(deleted_at,'') = ''",
          whereArgs: [opId],
          limit: 1,
        );
        if (opRows.isNotEmpty &&
            ((opRows.first['active'] as num?)?.toInt() ?? 1) == 1) {
          final n = '${opRows.first['name'] ?? ''}'.trim();
          if (n.isNotEmpty && !isPlaceholderDeviceName(n)) return n;
        }
      }
      final devId = (_deviceId ?? '').trim();
      if (devId.isNotEmpty) {
        final devRows = await db.query(
          'devices',
          columns: ['name'],
          where: 'id = ?',
          whereArgs: [devId],
          limit: 1,
        );
        if (devRows.isNotEmpty) {
          final n = '${devRows.first['name'] ?? ''}'.trim();
          if (n.isNotEmpty && !isPlaceholderDeviceName(n)) return n;
        }
      }
      final uRows = await db.query(
        'users',
        columns: ['name'],
        where: "is_me = 1 AND COALESCE(deleted_at,'') = ''",
        limit: 1,
      );
      if (uRows.isNotEmpty) {
        final n = '${uRows.first['name'] ?? ''}'.trim();
        if (n.isNotEmpty) return n;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L6812', e, stackTrace: st);
    }
    return 'هذا الجهاز';
  }

  Future<void> logActivity(String text, String refType, String refId) async {
    final db = await _db;
    final actor = await _resolveActorName(db);
    await db.insert('activity', {
      'text': text,
      'ref_type': refType,
      'ref_id': refId,
      'user_name': actor,
      'workspace_id': _workspaceId ?? defaultWorkspaceId,
      'created_at': DateTime.now().toIso8601String(),
    });
  }

  Future<void> logActivityTx(
    DatabaseExecutor txn,
    String text,
    String refType,
    String refId,
  ) async {
    final actor = await _resolveActorName(txn);
    await txn.insert('activity', {
      'text': text,
      'ref_type': refType,
      'ref_id': refId,
      'user_name': actor,
      'workspace_id': _workspaceId ?? defaultWorkspaceId,
      'created_at': DateTime.now().toIso8601String(),
    });
  }

  Future<List<Map<String, Object?>>> recentActivity({int limit = 80}) async {
    final db = await _db;
    final localRows = await db.query(
      'activity',
      orderBy: 'created_at DESC, id DESC',
      limit: limit,
    );
    final merged = <Map<String, Object?>>[
      for (final r in localRows) Map<String, Object?>.from(r),
    ];

    try {
      final devRows = await db.query('devices', columns: ['id', 'name']);
      final devNames = <String, String>{
        for (final d in devRows)
          if ('${d['id'] ?? ''}'.trim().isNotEmpty &&
              '${d['name'] ?? ''}'.trim().isNotEmpty)
            '${d['id']}'.trim(): '${d['name']}'.trim(),
      };
      final userRows = await db.query('users', columns: ['id', 'name']);
      final userNames = <int, String>{
        for (final u in userRows)
          if (u['id'] is num && '${u['name'] ?? ''}'.trim().isNotEmpty)
            (u['id'] as num).toInt(): '${u['name']}'.trim(),
      };

      final ourId = (_deviceId ?? '').trim();
      final localKeys = <String>{
        for (final r in localRows)
          '${r['ref_type'] ?? ''}:${r['ref_id'] ?? ''}',
      };

      final opRows = await db.query(
        'operations',
        where:
            "entity_type IN ('tx','voucher','item','account','user') AND COALESCE(device_id,'') != ''",
        orderBy: 'timestamp DESC',
        limit: limit * 2,
      );

      for (final o in opRows) {
        final devId = '${o['device_id'] ?? ''}'.trim();
        final entType = '${o['entity_type'] ?? ''}'.trim();
        final entId = '${o['entity_id'] ?? ''}'.trim();
        final opType = '${o['op_type'] ?? 'create'}'.trim();
        final ts = '${o['timestamp'] ?? o['device_time'] ?? ''}'.trim();
        if (devId == ourId && localKeys.contains('$entType:$entId')) {
          continue;
        }

        Map<String, Object?> payload = const {};
        try {
          final dec = jsonDecode('${o['payload'] ?? '{}'}');
          if (dec is Map) payload = Map<String, Object?>.from(dec);
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L6900', e, stackTrace: st);
        }

        final uid = (o['user_id'] as num?)?.toInt();
        var actor = '';
        for (final k in const ['cashier_name', 'created_by_name', 'device_name', 'user_name']) {
          final v = '${payload[k] ?? ''}'.trim();
          if (v.isNotEmpty && !isPlaceholderDeviceName(v)) {
            actor = v;
            break;
          }
        }
        if (actor.isEmpty && uid != null && (userNames[uid] ?? '').isNotEmpty) {
          actor = userNames[uid]!;
        }
        if (actor.isEmpty && (devNames[devId] ?? '').isNotEmpty) {
          actor = devNames[devId]!;
        }
        if (actor.isEmpty) {
          actor = devId == ourId ? 'هذا الجهاز' : 'جهاز عضو';
        } else if (devNames[devId] != null &&
            devNames[devId]!.isNotEmpty &&
            !actor.contains(devNames[devId]!)) {
          actor = '$actor (${devNames[devId]})';
        }

        final verb = switch (opType) {
          'delete_' => 'حذف',
          'restore' => 'استعادة',
          'update' => 'تعديل',
          _ => 'إنشاء',
        };
        final summary = switch (entType) {
          'tx' => () {
              final amt = (payload['amount'] as num?)?.toDouble() ?? 0.0;
              final cur = '${payload['currency'] ?? ''}'.trim();
              final desc = '${payload['description'] ?? ''}'.trim();
              final amtPart = amt > 0 ? ' ${Fmt.money(amt, 0)} $cur' : '';
              final descPart = desc.isNotEmpty ? ' · $desc' : '';
              return '$verb عملية$amtPart$descPart';
            }(),
          'voucher' => () {
              final amt = (payload['amount'] as num?)?.toDouble() ?? 0.0;
              final cur = '${payload['currency'] ?? ''}'.trim();
              final note = '${payload['note'] ?? ''}'.trim();
              return '$verb سند ${Fmt.money(amt, 0)} $cur${note.isNotEmpty ? ' · $note' : ''}';
            }(),
          'item' => '$verb صنف: ${payload['name'] ?? entId}',
          'account' => '$verb حساب: ${payload['name'] ?? entId}',
          'user' => '$verb صلاحية مستخدم: ${payload['name'] ?? entId}',
          _ => '$verb $entType #$entId',
        };

        merged.add({
          'id': -((o['version'] as num?)?.toInt() ?? merged.length + 1),
          'text': summary,
          'ref_type': entType,
          'ref_id': entId,
          'user_name': actor,
          'created_at': ts,
        });
      }

      merged.sort((a, b) {
        final ca = '${a['created_at'] ?? ''}';
        final cb = '${b['created_at'] ?? ''}';
        return cb.compareTo(ca);
      });
    } catch (e) {
      debugPrint('recentActivity merge error: $e');
    }

    if (merged.length > limit) {
      return merged.sublist(0, limit);
    }
    return merged;
  }

  // ==================== السندات ====================

  Future<List<Voucher>> vouchers({
    VoucherKind? kind,
    String? status,
    bool includeDeleted = false,
  }) async {
    final db = await _db;
    final where = <String>[];
    final args = <Object?>[];
    if (!includeDeleted) where.add("COALESCE(deleted_at,'') = ''");
    if (kind != null) {
      where.add('kind = ?');
      args.add(kind.code);
    }
    if (status != null && status.isNotEmpty) {
      where.add('status = ?');
      args.add(status);
    }
    final rows = await db.query(
      'vouchers',
      where: where.isEmpty ? null : where.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'id DESC',
    );
    return rows.map(Voucher.fromMap).toList();
  }

  Future<Voucher?> voucher(int id) async {
    final db = await _db;
    final r = await db.query('vouchers', where: 'id = ?', whereArgs: [id]);
    return r.isEmpty ? null : Voucher.fromMap(r.first);
  }

  /// ترقيم رقمي تسلسلي بحت (بدون أحرف/بادئات).
  Future<String> nextSeq(String counterKey, {String? table}) async {
    final db = await _db;
    return db
        .transaction((txn) => _nextSequence(txn, counterKey, table: table));
  }

  Future<String> _nextSequence(DatabaseExecutor db, String counterKey,
      {String? table}) async {
    final rows = await db.query('settings',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: [counterKey],
        limit: 1);
    var counter =
        rows.isEmpty ? 0 : int.tryParse('${rows.first['value']}') ?? 0;
    if (table != null &&
        !const {'transactions', 'vouchers', 'warehouse_transfers'}
            .contains(table)) {
      throw ArgumentError.value(table, 'table');
    }
    // ملاحظة: المعرّفات (id) صارت عالمية غير متسلسلة، لذلك لم يعد العدّاد
    // يعتمد على MAX(id)؛ الرقم التسلسلي هنا للعرض على الإيصال/إشعار العميل فقط.
    String invPrefix = '';
    int invStartNumber = 1;
    bool invYearlyReset = false;
    final currentYear = DateTime.now().year;

    if (table == 'transactions') {
      // جميع القراءات هنا عبر المنفّذ الممرر (db = txn) حصراً لتجنب أي deadlock.
      try {
        final invRows = await db.query(
          'settings',
          columns: ['key', 'value'],
          where: 'key IN (?, ?, ?, ?)',
          whereArgs: [
            kSettingInvoicePrefix,
            kSettingInvoiceStartNumber,
            kSettingInvoiceYearlyReset,
            kSettingInvoiceLastYear,
          ],
        );
        final invMap = <String, String>{
          for (final r in invRows)
            '${r['key'] ?? ''}': '${r['value'] ?? ''}',
        };
        invPrefix = sanitizeInvoicePrefix(invMap[kSettingInvoicePrefix]);
        invStartNumber =
            parseInvoiceStartNumber(invMap[kSettingInvoiceStartNumber]);
        invYearlyReset = invMap[kSettingInvoiceYearlyReset] == '1';
        if (invYearlyReset) {
          final lastYear =
              int.tryParse((invMap[kSettingInvoiceLastYear] ?? '').trim());
          if (lastYear != null && lastYear != currentYear) {
            counter = invStartNumber - 1;
          }
          await db.insert(
            'settings',
            {'key': kSettingInvoiceLastYear, 'value': '$currentYear'},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError(
          'repo.next_seq.invoice_settings',
          e,
          stackTrace: st,
        );
      }

      if (!invYearlyReset) {
        final r = await db.rawQuery(
            "SELECT MAX(CAST(reference AS INTEGER)) AS m FROM transactions "
            "WHERE reference GLOB '[0-9]*' "
            "AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
            [requireWorkspaceId, requireWorkspaceId]);
        final maxRef = (r.first['m'] as int?) ?? 0;
        if (maxRef > counter) counter = maxRef;
      }
      if (counter < invStartNumber - 1) {
        counter = invStartNumber - 1;
      }
    }
    final nextNum = counter + 1;
    await db.insert('settings', {'key': counterKey, 'value': '$nextNum'},
        conflictAlgorithm: ConflictAlgorithm.replace);
    // داخل مجموعة: رقم الفاتورة المعروض يسبقه رمز الجهاز حتى لا يتصادم
    // جهازان أنشآ الفاتورة نفسها بالتوازي (POS1-00142 مقابل POS2-00142).
    // المعرّف الداخلي (id) يبقى Snowflake عالمي الفرادة — هذا للعرض فقط.
    if (table == 'transactions') {
      try {
        final wm = await db.query('sync_meta',
            columns: ['value'],
            where: 'key = ?',
            whereArgs: ['workspaceMode'],
            limit: 1);
        final mode = WorkspaceMode.parse(
            wm.isEmpty ? null : wm.first['value'] as String?);
        final cfgRows = await db.query('settings',
            columns: ['value'],
            where: 'key = ?',
            whereArgs: ['devicePrefix'],
            limit: 1);
        var prefix = (cfgRows.isEmpty ? '' : '${cfgRows.first['value'] ?? ''}')
            .trim()
            .toUpperCase();
        if (prefix.isEmpty && mode.inGroup) {
          var devId = '';
          final idRows = await db.query('settings',
              columns: ['value'],
              where: 'key = ?',
              whereArgs: ['sync.deviceId'],
              limit: 1);
          if (idRows.isNotEmpty) {
            devId = '${idRows.first['value'] ?? ''}'.trim();
          }
          devId = devId.isNotEmpty ? devId : (_deviceId ?? '');
          var clean = devId.toUpperCase().replaceFirst(RegExp(r'^DEV-?'), '');
          clean = clean.replaceAll(RegExp(r'[^A-Z0-9]'), '');
          if (clean.length >= 2) {
            prefix = clean.substring(0, 2);
          } else if (clean.isNotEmpty) {
            prefix = clean;
          }
          if (prefix.isNotEmpty) {
            await db.insert('settings',
                {'key': 'devicePrefix', 'value': prefix},
                conflictAlgorithm: ConflictAlgorithm.replace);
          }
        }
        return formatInvoiceNumber(
          seq: nextNum,
          invoicePrefix: invPrefix,
          devicePrefix: prefix,
          yearlyReset: invYearlyReset,
          year: currentYear,
          inGroup: mode.inGroup,
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError(
          'repo.next_seq.format',
          e,
          stackTrace: st,
        );
        return formatInvoiceNumber(
          seq: nextNum,
          invoicePrefix: invPrefix,
          yearlyReset: invYearlyReset,
          year: currentYear,
        );
      }
    }
    return '$nextNum';
  }

  /// (PR-3+) استخراج أو اشتقاق بادئة الجهاز لترقيم السندات والفواتير لمنع التصادم.
  /// إذا كانت مسجلة في الإعدادات نعتمدها، وإلا نشتقها من هوية الجهاز بعد تنظيف 'DEV-'.
  Future<String> resolveDevicePrefix() async {
    try {
      final st = await settings();
      final cfg = (st['devicePrefix'] ?? '').trim().toUpperCase();
      if (cfg.isNotEmpty) {
        return cfg;
      }
      final devId = (st['sync.deviceId'] ?? _deviceId ?? '').trim();
      var clean = devId.toUpperCase().replaceFirst(RegExp(r'^DEV-?'), '');
      clean = clean.replaceAll(RegExp(r'[^A-Z0-9]'), '');
      if (clean.length >= 2) {
        final p = clean.substring(0, 2);
        await setSetting('devicePrefix', p);
        return p;
      } else if (clean.isNotEmpty) {
        final p = clean;
        await setSetting('devicePrefix', p);
        return p;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L7185', e, stackTrace: st);
    }
    return 'A';
  }

  /// الرقم التسلسلي التالي لأي عملية مالية (رقمي بحت).
  Future<String> nextTxNumber() => nextSeq('counter_tx', table: 'transactions');

  /// الرقم التسلسلي التالي للسند مع البادئة الحرفية حسب النوع وبادئة الجهاز.
  /// بصيغة [Prefix]-[Type]-[Sequence] (مثال: A-ق-0001 أو B-ص-0012).
  Future<String> nextVoucherNumber(VoucherKind kind) async {
    final key = 'counter_voucher_${kind.code}';
    final seq = await nextSeq(key);
    try {
      final wm = await (await _db).query('sync_meta',
          columns: ['value'],
          where: 'key = ?',
          whereArgs: ['workspaceMode'],
          limit: 1);
      final mode = WorkspaceMode.parse(
          wm.isEmpty ? null : wm.first['value'] as String?);
      final st = await settings();
      final hasExplicitPrefix = (st['devicePrefix'] ?? '').trim().isNotEmpty;
      if (mode.inGroup || hasExplicitPrefix) {
        final prefix = await resolveDevicePrefix();
        if (prefix.isNotEmpty) {
          return '$prefix-${kind.prefix}-${seq.padLeft(4, '0')}';
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L7213', e, stackTrace: st);
    }
    return '${kind.prefix}${seq.padLeft(4, '0')}';
  }

  Future<int> saveVoucher(Voucher v) async {
    _ensureNotVisitMode();
    final db = await _db;
    List<Map<String, Object?>> prev = const [];
    // [LED-C3] القفل التاريخي للسندات عند الإنشاء والتعديل معاً
    await _ensureNotAuditLockedDate(v.date);
    if (v.id == null) {
      if (v.status == 'approved' || v.status == 'cancelled') {
        await _ensureCan('approve_vouchers');
      } else {
        await _ensureCan('add_tx');
      }
    } else {
      prev = await db.query('vouchers',
          columns: ['status', 'tx_id', 'date'],
          where: 'id = ?',
          whereArgs: [v.id],
          limit: 1);
      final prevStatus =
          prev.isEmpty ? '' : ((prev.first['status'] as String?) ?? '');
      final prevTxId = prev.isNotEmpty ? (prev.first['tx_id'] as num?)?.toInt() : null;
      final statusChanged = prevStatus != v.status &&
          (v.status == 'approved' || v.status == 'cancelled');
      await _ensureCan(statusChanged ? 'approve_vouchers' : 'edit_tx');
      if (prev.isNotEmpty) {
        await _ensureNotAuditLockedDate(
          safeParseNullableDateTime(prev.first['date']),
        );
      }
      // [C6] منع تجاوز القفل التاريخي (Audit Lock) عبر تعديل السند المرتبط بالعملية
      final lockTxId = v.txId ?? prevTxId;
      if (lockTxId != null) {
        await _ensureNotAuditLocked(lockTxId);
      }
    }

    String mode;
    try {
      mode = await workspaceMode().timeout(
        const Duration(seconds: 2),
        onTimeout: () => 'standalone',
      );
    } catch (_) {
      mode = 'standalone';
    }
    final newSync = mode == 'standalone' ? 'synced' : 'pending';
    final nowDt = DateTime.now();
    final nowIso = nowDt.toIso8601String();

    final parsedTransferTo = (() {
      final m = RegExp(r'\[TRANSFER_TO:(\d+)\]').firstMatch(v.notes);
      return m != null ? int.tryParse(m.group(1)!) : null;
    })();
    final parsedTransferRate = (() {
      final m =
          RegExp(r'\[TRANSFER_RATE:([0-9]+(?:\.[0-9]+)?)\]').firstMatch(v.notes);
      final val = m != null ? double.tryParse(m.group(1)!) : null;
      return (val != null && val.isFinite && val > 0) ? val : null;
    })();
    final cleanVoucherNotes = v.notes
        .replaceAll(RegExp(r'\[TRANSFER_(?:TO|RATE):[^\]]+\]'), '')
        .trim();

    if (v.accountId != null) {
      final accRows = await db.query(
        'accounts',
        where: 'id = ?',
        whereArgs: [v.accountId!],
        limit: 1,
      );
      if (accRows.isNotEmpty) {
        final r = accRows.first;
        final acc = Account.fromMap(r);
        final accCur = acc.currency.trim();
        if (v.status != 'cancelled' &&
            accCur.isNotEmpty &&
            v.currency.trim().isNotEmpty &&
            v.currency.trim().toUpperCase() != accCur.toUpperCase()) {
          throw StateError(
            'عملة السند (${v.currency.trim()}) لا تطابق عملة الحساب «${acc.name}» ($accCur).',
          );
        }
        if (v.kind == VoucherKind.transfer &&
            v.status != 'cancelled' &&
            parsedTransferTo != null &&
            parsedTransferTo == v.accountId) {
          throw StateError('لا يمكن التحويل من الحساب إلى نفس الحساب.');
        }
        if (v.status == 'approved' && v.kind == VoucherKind.debit) {
          if (acc.isSuspended && acc.kind != AccountKind.supplier) {
            throw AccountCreditSuspendedException(
              accountId: v.accountId!,
              accountName: acc.name,
              reason: acc.suspendedReason,
            );
          }
          final limit = acc.creditLimit ?? 0.0;
          if (acc.kind != AccountKind.supplier && limit > 0 && v.amount > 0) {
            var currentBal = await balanceOf(acc);
            final existingTxId =
                v.txId ?? (prev.isNotEmpty ? prev.first['tx_id'] as int? : null);
            final prevWasApproved =
                prev.isNotEmpty && '${prev.first['status'] ?? ''}' == 'approved';
            if (prevWasApproved && existingTxId != null) {
              final oldTxRows = await db.query(
                'transactions',
                columns: const ['type', 'account_id', 'amount', 'currency', 'deleted_at'],
                where: 'id = ?',
                whereArgs: [existingTxId],
                limit: 1,
              );
              if (oldTxRows.isNotEmpty) {
                final oldTx = oldTxRows.first;
                final oldDel = '${oldTx['deleted_at'] ?? ''}'.trim();
                if (oldDel.isEmpty &&
                    oldTx['account_id'] == v.accountId &&
                    '${oldTx['type'] ?? ''}' == OpType.debit.code &&
                    '${oldTx['currency'] ?? ''}'.trim().toUpperCase() ==
                        accCur.toUpperCase()) {
                  currentBal -= ((oldTx['amount'] as num?) ?? 0.0).toDouble();
                }
              }
            }
            final projected = currentBal + v.amount;
            if (projected > limit + 0.0001) {
              throw StateError(
                'تجاوز حد الائتمان للحساب «${acc.name}»: الحد ${Fmt.money(limit)} — الرصيد المتوقع بعد السند ${Fmt.money(projected)}.',
              );
            }
          }
        }
      }
    }

    final activeOp = await activeShiftOperatorUser();
    late final int id;
    ({int accountId, String accountName})? reactivated;
    await db.transaction((txn) async {
      final voucherActorId =
          activeOp?.id ?? await _effectiveActorUserId(executor: txn);
      final rec = SyncRecorder(
        db: txn,
        deviceId: requireDeviceId,
        workspaceId: requireWorkspaceId,
        userId: voucherActorId,
      );
      id = v.id ?? newGlobalId();
      int? linkedTxId =
          v.txId ?? (prev.isNotEmpty ? prev.first['tx_id'] as int? : null);

      if (v.status == 'approved' && v.amount > 0) {
        final txType = switch (v.kind) {
          VoucherKind.receipt => OpType.inflow,
          VoucherKind.payment => OpType.outflow,
          VoucherKind.debit => OpType.debit,
          VoucherKind.credit => OpType.credit,
          VoucherKind.transfer => OpType.transfer,
        };
        if (txType == OpType.transfer) {
          final desc = v.statement.trim().isNotEmpty
              ? '${v.kind.label} #${v.number}: ${v.statement.trim()}'
              : '${v.kind.label} رقم #${v.number}';
          final txNotes = cleanVoucherNotes.isNotEmpty
              ? 'مرتبط بالسند #${v.number}\n$cleanVoucherNotes'
              : 'مرتبط بالسند #${v.number}';
          final curRates = <String, double>{
            for (final c in kDefaultCurrencies)
              c.code.trim().toUpperCase():
                  (c.rate.isFinite && c.rate > 0) ? c.rate : 1.0,
          };
          try {
            final curRows = await txn.query(
              'currencies',
              columns: const ['code', 'rate'],
              where: 'workspace_id = ?',
              whereArgs: [requireWorkspaceId],
            );
            for (final cr in curRows) {
              final code = '${cr['code'] ?? ''}'.trim().toUpperCase();
              final rate = (cr['rate'] as num?)?.toDouble() ?? 1.0;
              if (code.isNotEmpty && rate.isFinite && rate > 0) {
                curRates[code] = rate;
              }
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('repo.L7401', e, stackTrace: st);
          }

          var updatedExisting = false;
          if (linkedTxId != null) {
            final existingTx = await txn.query(
              'transactions',
              where: 'id = ?',
              whereArgs: [linkedTxId],
              limit: 1,
            );
            if (existingTx.isNotEmpty) {
              final existingFromId =
                  v.accountId ?? (existingTx.first['from_id'] as int?);
              final existingToId =
                  parsedTransferTo ?? (existingTx.first['to_id'] as int?);
              if (existingFromId == null ||
                  existingToId == null ||
                  existingFromId == existingToId) {
                throw StateError(
                  'لا يمكن اعتماد سند التحويل بدون تحديد حسابي التحويل (المصدر والوجهة).',
                );
              }
              // [C6] إعادة التحقق من وجود ونشاط حسابَي التحويل عند تحديث سند تحويل
              final fromRows = await txn.query(
                'accounts',
                columns: const ['id', 'currency'],
                where: "id = ? AND COALESCE(deleted_at,'') = ''",
                whereArgs: [existingFromId],
                limit: 1,
              );
              final toRows = await txn.query(
                'accounts',
                columns: const ['id', 'currency'],
                where: "id = ? AND COALESCE(deleted_at,'') = ''",
                whereArgs: [existingToId],
                limit: 1,
              );
              if (fromRows.isEmpty || toRows.isEmpty) {
                throw StateError('أحد حسابي التحويل غير موجود أو محذوف.');
              }
              final fromCur = '${fromRows.first['currency'] ?? ''}'.trim();
              final toCur = '${toRows.first['currency'] ?? ''}'.trim();
              final prevCur = '${existingTx.first['currency'] ?? ''}'.trim();
              final txCur = fromCur.isNotEmpty ? fromCur : v.currency;
              final existingRate =
                  ((existingTx.first['rate'] as num?)?.toDouble() ?? 1.0);
              final currencyChanged = prevCur.toUpperCase() != txCur.toUpperCase();
              final double resolvedRate;
              if (parsedTransferRate != null) {
                resolvedRate = parsedTransferRate;
              } else if (!currencyChanged &&
                  existingRate.isFinite &&
                  existingRate > 0) {
                resolvedRate = existingRate;
              } else if (txCur.isNotEmpty &&
                  toCur.isNotEmpty &&
                  txCur.toUpperCase() != toCur.toUpperCase()) {
                final rFrom = curRates[txCur.toUpperCase()] ?? 1.0;
                final rTo = curRates[toCur.toUpperCase()] ?? 1.0;
                resolvedRate = (rTo > 0) ? (rFrom / rTo) : 1.0;
              } else {
                resolvedRate = 1.0;
              }
              final patch = <String, Object?>{
                'account_id': null,
                'from_id': existingFromId,
                'to_id': existingToId,
                'type': OpType.transfer.code,
                'amount': v.amount,
                'currency': txCur,
                'rate': resolvedRate,
                'cashbox_id': null,
                'description': desc,
                'reference': v.number,
                'notes': txNotes,
                'status': 'done',
                'sync_state': newSync,
                'deleted_at': '',
                'date': v.date.toIso8601String(),
                'updated_at': nowIso,
              };
              await txn.update(
                'transactions',
                patch,
                where: 'id = ?',
                whereArgs: [linkedTxId],
              );
              // [C6] حذف أي حركات صندوق قديمة إذا تحوّل السند من قبض/صرف إلى تحويل
              await _deleteCashboxMovesForTxInTxn(
                txn,
                rec,
                linkedTxId,
                actorUserId: voucherActorId,
              );
              await rec.record(
                entityType: EntityKind.tx,
                entityId: '$linkedTxId',
                opType: OpKind.update,
                payload: {...existingTx.first, ...patch, 'id': linkedTxId},
              );
              updatedExisting = true;
            }
          }
          if (!updatedExisting) {
            final fromId = v.accountId;
            final toId = parsedTransferTo;
            if (fromId == null || toId == null || fromId == toId) {
              throw StateError(
                'لا يمكن اعتماد سند التحويل بدون تحديد حسابي المصدر والوجهة المختلفين.',
              );
            }
            final fromRows = await txn.query(
              'accounts',
              columns: const ['id', 'currency'],
              where: "id = ? AND COALESCE(deleted_at,'') = ''",
              whereArgs: [fromId],
              limit: 1,
            );
            final toRows = await txn.query(
              'accounts',
              columns: const ['id', 'currency'],
              where: "id = ? AND COALESCE(deleted_at,'') = ''",
              whereArgs: [toId],
              limit: 1,
            );
            if (fromRows.isEmpty || toRows.isEmpty) {
              throw StateError('أحد حسابي التحويل غير موجود أو محذوف.');
            }
            final fromCur = '${fromRows.first['currency'] ?? ''}'.trim();
            final toCur = '${toRows.first['currency'] ?? ''}'.trim();
            final txCur = fromCur.isNotEmpty ? fromCur : v.currency;
            final double transferRate;
            if (parsedTransferRate != null) {
              transferRate = parsedTransferRate;
            } else if (txCur.isNotEmpty &&
                toCur.isNotEmpty &&
                txCur.toUpperCase() != toCur.toUpperCase()) {
              final rFrom = curRates[txCur.toUpperCase()] ?? 1.0;
              final rTo = curRates[toCur.toUpperCase()] ?? 1.0;
              transferRate = (rTo > 0) ? (rFrom / rTo) : 1.0;
            } else {
              transferRate = 1.0;
            }
            linkedTxId = newGlobalId();
            final resolvedShiftId = v.shiftId ??
                await ShiftService.ensureOpenShiftIdInTxn(
                  txn,
                  workspaceId: requireWorkspaceId,
                  deviceId: _deviceId ?? '',
                  user: activeOp,
                );
            final newTx = Tx(
              id: linkedTxId,
              accountId: null,
              accountKind: AccountKind.general,
              type: OpType.transfer,
              amount: v.amount,
              currency: txCur,
              rate: transferRate,
              fromId: fromId,
              toId: toId,
              description: desc,
              reference: v.number,
              notes: txNotes,
              status: 'done',
              syncState: newSync,
              createdByUserId: v.createdByUserId ??
                  activeOp?.id ??
                  await _effectiveActorUserId(executor: txn),
              cashierName: v.cashierName.trim().isNotEmpty
                  ? v.cashierName.trim()
                  : (activeOp?.name ?? ''),
              shiftId: resolvedShiftId,
              date: v.date,
              createdAt: v.createdAt,
              updatedAt: nowDt,
            );
            final txMap = newTx.toMap()
              ..['id'] = linkedTxId
              ..['workspace_id'] = requireWorkspaceId
              ..['updated_at'] = nowIso;
            await txn.insert('transactions', txMap);
            await rec.record(
              entityType: EntityKind.tx,
              entityId: '$linkedTxId',
              opType: OpKind.create,
              payload: Map<String, Object?>.from(txMap)
                ..['items'] = const <Map<String, Object?>>[],
            );
          }
        } else if (v.accountId != null || _allowsAnonymousAccount(txType)) {
          var accKind = v.kind == VoucherKind.payment
              ? AccountKind.supplier
              : AccountKind.customer;
          if (v.accountId != null) {
            final accRows = await txn.query(
              'accounts',
              columns: const <String>['kind'],
              where: 'id = ?',
              whereArgs: [v.accountId],
              limit: 1,
            );
            if (accRows.isNotEmpty) {
              accKind = AccountKind.fromCode(
                  '${accRows.first['kind'] ?? 'customer'}');
            }
          } else {
            accKind = AccountKind.general;
          }
          final desc = v.statement.trim().isNotEmpty
              ? '${v.kind.label} #${v.number}: ${v.statement.trim()}'
              : '${v.kind.label} رقم #${v.number}';
          final txNotes = v.notes.trim().isNotEmpty
              ? 'مرتبط بالسند #${v.number}\n${v.notes.trim()}'
              : 'مرتبط بالسند #${v.number}';

          var updatedExisting = false;
          if (linkedTxId != null) {
            final existingTx = await txn.query(
              'transactions',
              where: 'id = ?',
              whereArgs: [linkedTxId],
              limit: 1,
            );
            if (existingTx.isNotEmpty) {
              // [M3] إعادة احتساب سعر الصرف عند تغيير عملة السند المعتمد بدلاً من إعادة استخدام السعر القديم
              final prevCur = '${existingTx.first['currency'] ?? ''}'.trim();
              final prevRate =
                  ((existingTx.first['rate'] as num?)?.toDouble() ?? 1.0);
              var resolvedRate =
                  (prevRate.isFinite && prevRate > 0) ? prevRate : 1.0;
              if (prevCur.toUpperCase() != v.currency.trim().toUpperCase() ||
                  resolvedRate == 1.0) {
                final curRates = await _loadCurrencyRatesInEx(txn);
                resolvedRate =
                    curRates[v.currency.trim().toUpperCase()] ?? 1.0;
              }
              final patch = <String, Object?>{
                'account_id': v.accountId,
                'account_kind': accKind.code,
                'type': txType.code,
                'amount': v.amount,
                'currency': v.currency,
                'rate': resolvedRate,
                'description': desc,
                'reference': v.number,
                'notes': txNotes,
                'status': 'done',
                'sync_state': newSync,
                'deleted_at': '',
                if (v.cashboxId != null) 'cashbox_id': v.cashboxId,
                'date': v.date.toIso8601String(),
                'updated_at': nowIso,
              };
              await txn.update(
                'transactions',
                patch,
                where: 'id = ?',
                whereArgs: [linkedTxId],
              );
              final cbId = await _syncCashboxMoveForTxInTxn(
                txn,
                rec,
                txId: linkedTxId,
                type: txType,
                amount: v.amount,
                currency: v.currency,
                rate: resolvedRate,
                explicitCashboxId:
                    v.cashboxId ?? (existingTx.first['cashbox_id'] as num?)?.toInt(),
                voucherId: id,
                shiftId: (existingTx.first['shift_id'] as num?)?.toInt(),
                date: v.date,
                description: desc,
                refKind: 'voucher',
                actorUserId: voucherActorId,
              );
              final payloadMap = {...existingTx.first, ...patch, 'id': linkedTxId};
              payloadMap['cashbox_id'] = cbId;
              await rec.record(
                entityType: EntityKind.tx,
                entityId: '$linkedTxId',
                opType: OpKind.update,
                payload: payloadMap,
              );
              updatedExisting = true;
            }
          }
          if (!updatedExisting) {
            linkedTxId = newGlobalId();
            final resolvedShiftId = v.shiftId ??
                await ShiftService.ensureOpenShiftIdInTxn(
                  txn,
                  workspaceId: requireWorkspaceId,
                  deviceId: _deviceId ?? '',
                  user: activeOp,
                );
            final voucherRates = await _loadCurrencyRatesInEx(txn);
            final voucherRate =
                voucherRates[v.currency.trim().toUpperCase()] ?? 1.0;
            final newTx = Tx(
              id: linkedTxId,
              accountId: v.accountId,
              accountKind: accKind,
              type: txType,
              amount: v.amount,
              currency: v.currency,
              rate: voucherRate,
              description: desc,
              reference: v.number,
              notes: txNotes,
              status: 'done',
              syncState: newSync,
              createdByUserId: v.createdByUserId ?? voucherActorId,
              cashierName: v.cashierName.trim().isNotEmpty
                  ? v.cashierName.trim()
                  : (activeOp?.name ?? ''),
              shiftId: resolvedShiftId,
              deviceId: _deviceId ?? '',
              cashboxId: v.cashboxId,
              date: v.date,
              createdAt: v.createdAt,
              updatedAt: nowDt,
            );
            final txMap = newTx.toMap()
              ..['id'] = linkedTxId
              ..['workspace_id'] = requireWorkspaceId
              ..['updated_at'] = nowIso;
            await txn.insert('transactions', txMap);
            final cbId = await _syncCashboxMoveForTxInTxn(
              txn,
              rec,
              txId: linkedTxId,
              type: txType,
              amount: v.amount,
              currency: v.currency,
              rate: voucherRate,
              explicitCashboxId: v.cashboxId,
              voucherId: id,
              shiftId: resolvedShiftId,
              date: v.date,
              description: desc,
              refKind: 'voucher',
              actorUserId: voucherActorId,
            );
            final payloadMap = Map<String, Object?>.from(txMap);
            if (cbId != null) payloadMap['cashbox_id'] = cbId;
            await rec.record(
              entityType: EntityKind.tx,
              entityId: '$linkedTxId',
              opType: OpKind.create,
              payload: payloadMap..['items'] = const <Map<String, Object?>>[],
            );
          }
        }
      } else if ((v.status == 'cancelled' ||
              v.status == 'draft' ||
              v.status == 'pending') &&
          linkedTxId != null) {
        final existingTx = await txn.query(
          'transactions',
          where: 'id = ?',
          whereArgs: [linkedTxId],
          limit: 1,
        );
        if (existingTx.isNotEmpty) {
          final actorId = voucherActorId;
          final patch = <String, Object?>{
            'deleted_at': nowIso,
            'deleted_by': actorId,
            'status': 'cancelled',
            'updated_at': nowIso,
          };
          await txn.update(
            'transactions',
            patch,
            where: 'id = ?',
            whereArgs: [linkedTxId],
          );
          await _deleteCashboxMovesForTxInTxn(
            txn,
            rec,
            linkedTxId,
            actorUserId: actorId,
          );
          await rec.record(
            entityType: EntityKind.tx,
            entityId: '$linkedTxId',
            opType: OpKind.delete_,
            payload: {...existingTx.first, ...patch},
          );
        }
      }

      final voucherToSave = v.copyWith(txId: linkedTxId, updatedAt: nowDt);
      if (v.id == null) {
        final vMap = voucherToSave.toMap()
          ..['id'] = id
          ..['workspace_id'] = requireWorkspaceId;
        await txn.insert('vouchers', vMap);
        await rec.record(
          entityType: EntityKind.voucher,
          entityId: '$id',
          opType: OpKind.create,
          payload: vMap,
        );
        await logActivityTx(
            txn, '${v.kind.label} ${v.number}', 'voucher', '$id');
      } else {
        final vMap = voucherToSave.toMap()
          ..['id'] = id
          ..['workspace_id'] = requireWorkspaceId;
        await txn.update('vouchers', vMap, where: 'id = ?', whereArgs: [id]);
        await rec.record(
          entityType: EntityKind.voucher,
          entityId: '$id',
          opType: OpKind.update,
          payload: vMap,
        );
        await logActivityTx(
            txn, 'تعديل ${v.kind.label} ${v.number}', 'voucher', '$id');
      }

      if (v.status == 'approved' && v.accountId != null && v.accountId! > 0) {
        reactivated = await _autoReactivateCreditIfSettledInTxn(
          txn,
          rec,
          v.accountId!,
          nowIso,
        );
      }
    });
    if (reactivated != null) {
      await notify(
        title: 'تم إعادة تفعيل البيع الآجل تلقائياً: ${reactivated!.accountName}',
        body: 'تم سداد رصيد العميل بالكامل عبر السند وأصبح البيع الآجل متاحاً تلقائياً.',
        kind: 'info',
        entityType: 'account',
        entityId: '${reactivated!.accountId}',
      );
    }
    return id;
  }

  Future<void> deleteVoucher(int id) async {
    _ensureNotVisitMode();
    await _ensureCan('delete_tx');
    final db = await _db;
    final nowIso = DateTime.now().toIso8601String();
    final r = await db.query('vouchers', where: 'id = ?', whereArgs: [id]);
    // [C6/LED-C3] منع تجاوز القفل التاريخي (Audit Lock) عبر حذف السند أو تاريخه
    if (r.isNotEmpty) {
      await _ensureNotAuditLockedDate(
        safeParseNullableDateTime(r.first['date']),
      );
      final lockTxId = (r.first['tx_id'] as num?)?.toInt();
      if (lockTxId != null) {
        await _ensureNotAuditLocked(lockTxId);
      }
    }
    await db.transaction((txn) async {
      final actorId = await _effectiveActorUserId(executor: txn);
      final rec = SyncRecorder(
        db: txn,
        deviceId: requireDeviceId,
        workspaceId: requireWorkspaceId,
        userId: actorId,
      );
      Map<String, Object?> voucherPayload = {'id': id, 'deleted_at': nowIso, 'deleted_by': actorId, 'updated_at': nowIso};
      if (r.isNotEmpty) {
        voucherPayload = {
          ...r.first,
          'deleted_at': nowIso,
          'deleted_by': actorId,
          'updated_at': nowIso,
        };
        final linkedTxId = r.first['tx_id'] as int?;
        if (linkedTxId != null) {
          final existingTx = await txn.query(
            'transactions',
            where: 'id = ?',
            whereArgs: [linkedTxId],
            limit: 1,
          );
          if (existingTx.isNotEmpty) {
            final patch = <String, Object?>{
              'deleted_at': nowIso,
              'deleted_by': actorId,
              'status': 'cancelled',
              'updated_at': nowIso,
            };
            await txn.update(
              'transactions',
              patch,
              where: 'id = ?',
              whereArgs: [linkedTxId],
            );
            await _deleteCashboxMovesForTxInTxn(
              txn,
              rec,
              linkedTxId,
              actorUserId: actorId,
            );
            await rec.record(
              entityType: EntityKind.tx,
              entityId: '$linkedTxId',
              opType: OpKind.delete_,
              payload: {...existingTx.first, ...patch},
            );
          }
        }
        await txn.insert('trash', {
          'store': 'vouchers',
          'payload': jsonEncode(r.first),
          'label': 'سند ${r.first['number']}',
          'created_at': nowIso,
        });
      }
      // [C6] حذف ناعم للسند (soft delete) مع إرسال الحمولة الكاملة للمزامنة
      await txn.update(
        'vouchers',
        {
          'deleted_at': nowIso,
          'deleted_by': actorId,
          'updated_at': nowIso,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      await rec.record(
        entityType: EntityKind.voucher,
        entityId: '$id',
        opType: OpKind.delete_,
        payload: voucherPayload,
      );
      await logActivityTx(txn, 'حذف سند', 'voucher', '$id');
    });
  }

  // ==================== المستخدمون ====================

  Future<List<AppUser>> users({bool includeDeleted = false}) async {
    final db = await _db;
    final rows = await db.query(
      'users',
      where: includeDeleted ? null : "COALESCE(deleted_at,'') = ''",
      orderBy: 'id ASC',
    );
    if (includeDeleted) return rows.map(AppUser.fromMap).toList();
    // (دفعة 58 — متطلب 3) استبعاد نسخ الظل المكررة: انضمامات قديمة كانت
    // تُنشئ مستخدم ظل جديداً لكل انضمام بنفس الاسم — نعرض الأحدث فقط
    // لكل اسم ظل (is_me=0) وتبقى حسابات المستخدمين الحقيقية كما هي.
    final seenShadow = <String>{};
    final out = <AppUser>[];
    for (final r in rows.reversed) {
      final isMe = (r['is_me'] as int? ?? 0) == 1;
      final name = '${r['name'] ?? ''}'.trim();
      if (!isMe && name.isNotEmpty) {
        if (seenShadow.contains(name)) continue;
        seenShadow.add(name);
      }
      out.add(AppUser.fromMap(r));
    }
    return out.reversed.toList();
  }

  /// معرف المشغّل النشط محلياً على هذا الجهاز (يسمح بالتبديل بين موظفي الجهاز دون تغيير صلاحيات الجهاز أو المالك).
  Future<int?> activeOperatorUserId() async {
    if (_activeOperatorUserId != null) return _activeOperatorUserId;
    try {
      final db = await _db;
      final rows = await db.query(
        'sync_meta',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: [_kActiveOperatorMetaKey],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        final parsed = int.tryParse('${rows.first['value'] ?? ''}'.trim());
        if (parsed != null && parsed > 0) {
          _activeOperatorUserId = parsed;
          return parsed;
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L7986', e, stackTrace: st);
    }
    return null;
  }

  /// يتحقق من أن المستخدم الهدف فعّال وغير محذوف ومسموح بتشغيله على هذا الجهاز.
  Future<AppUser> _validateOperatorTargetForDevice(AppUser candidate) async {
    AppUser effective = candidate;
    final db = await _db;
    if (effective.id != null) {
      final rows = await db.query(
        'users',
        where: "id = ? AND COALESCE(deleted_at,'') = ''",
        whereArgs: [effective.id],
        limit: 1,
      );
      if (rows.isEmpty) {
        throw StateError('المستخدم المطلوب غير موجود أو تم حذفه.');
      }
      effective = AppUser.fromMap(rows.first);
    }
    if (!effective.active) {
      throw StateError('لا يمكن تفعيل حساب مستخدم موقوف.');
    }

    final mode = await workspaceMode();
    final isOwner = await isWorkspaceOwner();
    final ownDevId = (_deviceId ?? '').trim().isNotEmpty
        ? _deviceId!.trim()
        : (await settings())['sync.deviceId']?.trim() ?? '';
    final uDev = effective.deviceId.trim();

    if (uDev.isNotEmpty && ownDevId.isNotEmpty && uDev != ownDevId) {
      throw StateError('لا يمكن تفعيل حساب مستخدم مرتبط بجهاز آخر على هذا الجهاز.');
    }

    final otherDeviceAssignedUids = <int>{};
    int? ownDeviceAssignedUid;
    try {
      final devRows = await db.query('devices', columns: ['id', 'user_id']);
      for (final r in devRows) {
        final dId = '${r['id'] ?? ''}'.trim();
        final uId = (r['user_id'] as num?)?.toInt();
        if (uId == null) continue;
        if (dId == ownDevId && ownDevId.isNotEmpty) {
          ownDeviceAssignedUid = uId;
        } else if (dId.isNotEmpty && dId != ownDevId) {
          otherDeviceAssignedUids.add(uId);
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L8035', e, stackTrace: st);
    }

    if (effective.id != null &&
        otherDeviceAssignedUids.contains(effective.id!) &&
        uDev != ownDevId) {
      throw StateError('لا يمكن تفعيل حساب موكّل لجهاز آخر على هذا الجهاز.');
    }

    if (mode == 'member' && !isOwner) {
      if (effective.role == UserRole.admin) {
        throw StateError('لا يمكن تفعيل حساب مدير النظام على جهاز عضو.');
      }
      final ceiling = await deviceAssignedUser();
      final matchesOwnDevice = ownDevId.isNotEmpty && uDev == ownDevId;
      final matchesCeiling = ceiling?.id != null && effective.id == ceiling!.id;
      if (!matchesOwnDevice && !matchesCeiling && !effective.isMe) {
        throw StateError('المستخدم غير مصرّح له بالعمل على جهاز العضو هذا.');
      }
    } else if (ownDevId.isNotEmpty &&
        uDev.isEmpty &&
        effective.id != null &&
        !effective.isMe &&
        effective.id != ownDeviceAssignedUid) {
      throw StateError('المستخدم غير مرتبط بهذا الجهاز.');
    }

    return effective;
  }

  /// تبديل المشغّل الفعّال على هذا الجهاز فقط:
  /// يُبقي `users.is_me` مثبّتاً على مالك/مقعد الجهاز دون تغييره، ويحفظ المشغّل المختار محلياً.
  Future<void> setActiveOperatorUser(AppUser user) async {
    _ensureNotVisitMode();
    final validated = await _validateOperatorTargetForDevice(user);
    final db = await _db;
    final uid = validated.id ?? user.id;
    _activeOperatorUserId = uid;
    if (uid != null) {
      _currentUserId = uid;
    }
    try {
      await db.insert(
        'sync_meta',
        {'key': _kActiveOperatorMetaKey, 'value': '${uid ?? ''}'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L8081', e, stackTrace: st);
    }
  }

  /// قائمة المستخدمين المتاحين لجهاز محدد (أو الجهاز الحالي):
  /// - إن كان للمستخدم `deviceId` مخصص: لا يظهر إلا في ذلك الجهاز فقط.
  /// - إن كان على جهاز عضو: تُستبعد حسابات المدير والمستخدمون المربوطون بأجهزة أخرى،
  ///   مع تضمين مستخدم الجهاز الموكل (`deviceAssignedUser`) دائماً.
  Future<List<AppUser>> usersForDevice({
    String? deviceId,
    bool includeInactive = false,
  }) async {
    final all = await users();
    final mode = await workspaceMode();
    final isOwner = await isWorkspaceOwner();
    final ownDevId = (_deviceId ?? '').trim().isNotEmpty
        ? _deviceId!.trim()
        : (await settings())['sync.deviceId']?.trim() ?? '';
    final targetDevId = (deviceId ?? ownDevId).trim();

    // معرفات المستخدمين المربوطين حصراً بسجلات أجهزة أخرى في الروستر مقابل الجهاز الهدف.
    final otherDeviceAssignedUids = <int>{};
    final targetDeviceAssignedUids = <int>{};
    try {
      final db = await _db;
      final devRows = await db.query('devices', columns: ['id', 'user_id']);
      for (final r in devRows) {
        final dId = '${r['id'] ?? ''}'.trim();
        final uId = (r['user_id'] as num?)?.toInt();
        if (uId == null) continue;
        if (targetDevId.isNotEmpty && dId == targetDevId) {
          targetDeviceAssignedUids.add(uId);
        } else if (dId.isNotEmpty && dId != targetDevId) {
          otherDeviceAssignedUids.add(uId);
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L8116', e, stackTrace: st);
    }

    final ceiling = (mode == 'member' && !isOwner) ? await deviceAssignedUser() : null;
    final isOwnOwnerTarget = (mode != 'member' || isOwner) &&
        (targetDevId.isEmpty || (ownDevId.isNotEmpty && targetDevId == ownDevId));
    final out = <AppUser>[];
    final seenIds = <int>{};

    for (final u in all) {
      if (!includeInactive && !u.active) continue;
      final uDev = u.deviceId.trim();
      final isAssignedToOther =
          u.id != null && otherDeviceAssignedUids.contains(u.id!);
      final isAssignedToTarget =
          u.id != null && targetDeviceAssignedUids.contains(u.id!);

      // حظر قاطع لأي مستخدم مربوط بجهاز آخر (بمن فيهم أصحاب role == admin).
      if (isAssignedToOther && uDev != targetDevId) continue;

      if (mode == 'member' && !isOwner) {
        if (u.role == UserRole.admin) continue;
        final matchesTarget = targetDevId.isNotEmpty && uDev == targetDevId;
        final isMyCeiling = ceiling?.id != null && u.id == ceiling!.id;
        final isLegacyOwn =
            uDev.isEmpty && !isAssignedToOther && (u.isMe || isAssignedToTarget);
        if (!matchesTarget && !isMyCeiling && !isLegacyOwn) continue;
      } else if (targetDevId.isNotEmpty) {
        final matchesTarget = uDev == targetDevId;
        final isLegacyOwn =
            uDev.isEmpty && !isAssignedToOther && (u.isMe || isAssignedToTarget);
        // لا نُخفي الحساب الأساسي للمدير/المالك على جهازه إذا كان device_id فارغاً (حالة ما قبل الربط).
        final isOwnerPrimaryAdmin = isOwnOwnerTarget &&
            u.role == UserRole.admin &&
            !isAssignedToOther &&
            uDev.isEmpty;
        if (!matchesTarget && !isLegacyOwn && !isOwnerPrimaryAdmin) continue;
      }

      if (u.id != null) seenIds.add(u.id!);
      out.add(u);
    }

    if (ceiling != null &&
        ceiling.role != UserRole.admin &&
        (includeInactive || ceiling.active) &&
        (ceiling.id == null || !seenIds.contains(ceiling.id!))) {
      out.insert(0, ceiling);
    }

    out.sort((a, b) {
      if (a.isMe != b.isMe) return a.isMe ? -1 : 1;
      if (a.role == UserRole.admin && b.role != UserRole.admin) return -1;
      if (b.role == UserRole.admin && a.role != UserRole.admin) return 1;
      return a.name.compareTo(b.name);
    });
    return out;
  }

  /// المشغّل الفعلي صاحب الجلسة/الوردية على هذا الجهاز (يتجاهل هوية وضع الزيارة المؤقت).
  Future<AppUser?> activeShiftOperatorUser() =>
      _resolveCurrentUser(allowVisitMode: false);

  Future<AppUser?> currentUser() => _resolveCurrentUser(allowVisitMode: true);

  AppUser _clampUserToMemberCeiling(AppUser candidate, AppUser? assigned) {
    final ceilingRole = assigned?.role ?? UserRole.cashier;
    final ceilingPerms = ceilingRole == UserRole.agent
        ? defaultPerms(UserRole.agent)
        : (assigned?.permissions.isNotEmpty == true
            ? assigned!.permissions
            : defaultPerms(ceilingRole));
    final effectiveRole = UserRole.clampToCeiling(candidate.role, ceilingRole);
    final candidatePerms = candidate.permissions.isNotEmpty
        ? candidate.permissions
        : defaultPerms(effectiveRole);
    final intersected = <String, bool>{
      for (final p in kPerms)
        p.key: (candidatePerms[p.key] ?? false) && (ceilingPerms[p.key] ?? false),
    };
    final canDiscountCeiling = (assigned?.canApplyDiscount ?? false) &&
        (candidate.canApplyDiscount || candidate.id == assigned?.id);
    return candidate.copyWith(
      role: effectiveRole,
      permissions: intersected,
      canApplyDiscount: canDiscountCeiling,
      isMe: true,
    );
  }

  Future<AppUser?> _resolveCurrentUser({required bool allowVisitMode}) async {
    final mode = await workspaceMode();
    final isOwner = await isWorkspaceOwner();
    final db = await _db;

    if (allowVisitMode && _visitUser != null) {
      final visitor = _visitUser!;
      if (mode == 'member' && !isOwner) {
        final assignedRaw = await deviceAssignedUser();
        final assigned =
            (assignedRaw != null && assignedRaw.role != UserRole.admin)
                ? assignedRaw
                : null;
        return _clampUserToMemberCeiling(visitor, assigned);
      }
      return visitor.copyWith(isMe: true);
    }

    // ══ في وضع العضو: السقف الصارم هو صلاحيات الجهاز الممنوحة من المدير،
    // مع السماح بتبديل اسم/هوية الموظف المسجّل لهذا الجهاز وتقييده ضمن السقف الأعلى ══
    if (mode == 'member' && !isOwner) {
      final assignedRaw = await deviceAssignedUser();
      final assigned =
          (assignedRaw != null && assignedRaw.role != UserRole.admin)
              ? assignedRaw
              : null;
      final ownDevId = (_deviceId ?? '').trim();
      final opId = await activeOperatorUserId();
      if (opId != null) {
        final opUser = await userById(opId);
        if (opUser != null &&
            opUser.active &&
            opUser.role != UserRole.admin &&
            (opUser.deviceId.trim().isEmpty ||
                opUser.deviceId.trim() == ownDevId ||
                opUser.id == assigned?.id)) {
          return _clampUserToMemberCeiling(opUser, assigned);
        }
      }
      if (assigned != null) {
        return assigned.copyWith(isMe: true);
      }
    }

    // في وضع المالك/المستقل: نحترم المشغّل النشط المحفوظ في sync_meta دون المساس بـ users.is_me أو ترقية الكاشير
    final opId = await activeOperatorUserId();
    if (opId != null) {
      final opUser = await userById(opId);
      if (opUser != null && opUser.active && (isOwner || opUser.role != UserRole.admin)) {
        if (opUser.role == UserRole.admin && isOwner) {
          // متابعة فحص تعافي المالك أدناه عند كون المشغّل هو المدير
        } else {
          _currentUserId = opUser.id;
          return opUser.copyWith(isMe: true);
        }
      }
    }

    // 1. المستخدم الفعلي المعيّن كـ is_me = 1 في جدول users
    final myUsers = await db.query(
      'users',
      where: "is_me = 1 AND COALESCE(deleted_at,'') = ''",
      limit: 1,
    );
    if (myUsers.isNotEmpty) {
      final u = AppUser.fromMap(myUsers.first);
      // ══ حماية سيادية مطلقة للمالك ══
      // إذا كان هذا الجهاز مالك المنشأة، نضمن وجود مدير نظام؛ لكن إذا بدّل المالك
      // يدوياً لموظف آخر (مع وجود مدير آخر) نحترم هوية ذلك الموظف للوردية.
      if (isOwner) {
        var healedUser = u;
        var needsUpdate = false;
        final patch = <String, Object?>{};

        final otherAdmin = await db.query('users',
            where: "role = 'admin' AND id != ? AND COALESCE(deleted_at,'') = ''",
            whereArgs: [u.id],
            limit: 1);

        if (u.role == UserRole.agent ||
            (u.role != UserRole.admin && otherAdmin.isEmpty)) {
          final adminPerms = defaultPerms(UserRole.admin).keys.join(',');
          patch['role'] = UserRole.admin.code;
          patch['permissions'] = adminPerms;
          patch['is_me'] = 1;
          patch['active'] = 1;
          healedUser = healedUser.copyWith(
            role: UserRole.admin,
            permissions: defaultPerms(UserRole.admin),
            active: true,
            isMe: true,
          );
          needsUpdate = true;
        }

        // فحص تلوث اسم المالك (لرتبة admin فقط) باسم أي جهاز عضو
        if (healedUser.role == UserRole.admin) {
          final memberDevs = await db.query('devices', where: "is_owner = 0");
          final memberNames = memberDevs
              .map((d) => (d['name'] as String?)?.trim() ?? '')
              .where((n) => n.isNotEmpty)
              .toSet();

          if (memberNames.contains(healedUser.name.trim()) ||
              healedUser.name.trim().isEmpty) {
            final ownerDev =
                await db.query('devices', where: "is_owner = 1", limit: 1);
            final ownerDevName = ownerDev.isNotEmpty
                ? (ownerDev.first['name'] as String?)?.trim()
                : null;
            final st = await settings();
            final settingName = st['sync.deviceName'];
            final preferredName = (settingName != null &&
                    settingName.trim().isNotEmpty &&
                    !memberNames.contains(settingName.trim()))
                ? settingName.trim()
                : ((ownerDevName != null &&
                        ownerDevName.isNotEmpty &&
                        !memberNames.contains(ownerDevName))
                    ? ownerDevName
                    : 'المدير');
            patch['name'] = preferredName;
            healedUser = healedUser.copyWith(name: preferredName);
            needsUpdate = true;
          }
        }

        if (needsUpdate) {
          patch['updated_at'] = DateTime.now().toIso8601String();
          await db.update('users', patch, where: 'id = ?', whereArgs: [u.id]);
          if (healedUser.role == UserRole.admin) {
            await ensureSelfPermissionRow(roleCode: 'admin');
          }
        }
        return healedUser.copyWith(isMe: true);
      }
      return u;
    }

    // 2. إذا كان هناك معرف مستخدم محدد مسبقاً للجلسة
    if (_currentUserId != null) {
      final u = await userById(_currentUserId!);
      if (u != null && u.active) {
        if (isOwner && u.role != UserRole.admin) {
          final otherAdmin = await db.query('users',
              where: "role = 'admin' AND id != ? AND COALESCE(deleted_at,'') = ''",
              whereArgs: [u.id],
              limit: 1);
          if (otherAdmin.isNotEmpty) {
            return u.copyWith(isMe: true);
          }
          final adminPerms = defaultPerms(UserRole.admin).keys.join(',');
          await db.update('users', {
            'role': UserRole.admin.code,
            'permissions': adminPerms,
            'is_me': 1,
            'active': 1,
          }, where: 'id = ?', whereArgs: [u.id]);
          await ensureSelfPermissionRow(roleCode: 'admin');
          return u.copyWith(
            role: UserRole.admin,
            permissions: defaultPerms(UserRole.admin),
            active: true,
            isMe: true,
          );
        }
        return u.copyWith(isMe: true);
      }
    }

    // 3. في وضع العضو أو لأي جهاز ليس مالك المنشأة:
    if (mode == 'member' || !isOwner) {
      final assigned = await deviceAssignedUser();
      if (assigned != null && assigned.role != UserRole.admin) return assigned;
      // الرتبة الافتراضية الصارمة لأي جهاز/مستخدم منضم هي 'cashier'
      final devRow = await ownDeviceRow();
      final devName = (devRow?['name'] as String?)?.trim();
      final effectiveName =
          (devName != null && devName.isNotEmpty) ? devName : 'كاشير';
      return AppUser(
        id: null,
        name: effectiveName,
        role: UserRole.cashier,
        permissions: defaultPerms(UserRole.cashier),
        active: true,
        isMe: true,
        createdAt: DateTime.now(),
        updatedAt: DateTime.now(),
      );
    }

    // 4. للمالك فقط في الوضع المستقل أو المضيف: فحص المستخدمين المسجلين في النظام
    if (isOwner) {
      final all = await users();
      if (all.isNotEmpty) {
        final admins = all.where((u) => u.role == UserRole.admin).toList();
        if (admins.isNotEmpty) {
          await db.update('users', {'is_me': 1}, where: 'id = ?', whereArgs: [admins.first.id]);
          return admins.first.copyWith(isMe: true);
        }
        // لا يوجد أي مدير! رُمّم أول مستخدم ليكون مدير النظام فوراً
        final first = all.first;
        final adminPerms = defaultPerms(UserRole.admin).keys.join(',');
        await db.update('users', {
          'role': UserRole.admin.code,
          'permissions': adminPerms,
          'is_me': 1,
          'active': 1,
        }, where: 'id = ?', whereArgs: [first.id]);
        await ensureSelfPermissionRow(roleCode: 'admin');
        return first.copyWith(
          role: UserRole.admin,
          permissions: defaultPerms(UserRole.admin),
          active: true,
          isMe: true,
        );
      }
      return await _ownerFallbackUser();
    }

    return null;
  }

  /// ══ (2026-09-22) المالك لا يُقفل أبداً ══
  /// إن تعذّر إسناد مستخدم لهذا الجهاز وهو المالك (ملكية منقولة، تعيين
  /// لم يصل، استرجاع بجوجل) نرجع هوية مدير كاملة ونضمن صف صلاحيات
  /// فعّال — بدونه تظهر شارة «بلا صلاحية» فوق شاشة المدير.
  Future<AppUser?> _ownerFallbackUser() async {
    try {
      if (!await isWorkspaceOwner()) return null;
      await ensureSelfPermissionRow(roleCode: 'admin');
      final now = DateTime.now();
      return AppUser(
        id: null,
        name: 'المدير',
        role: UserRole.admin,
        permissions: defaultPerms(UserRole.admin),
        active: true,
        isMe: true,
        createdAt: now,
        updatedAt: now,
      );
    } catch (_) {
      return null;
    }
  }

  /// حقن/تفعيل صف الصلاحيات للمستخدم الحالي: يُستدعى عند تسجيل الدخول
  /// أو إكمال الإعداد أو كلما لزم الأمر، فيضمن وجود صف في user_permissions
  /// بـ is_active = 1 والدور المناسب — لا صف ⇒ لا صلاحية تظهر في الواجهة.
  Future<void> ensureSelfPermissionRow({String? roleCode}) async {
    try {
      final st = await settings();
      final email = (st[accountEmailKey] ?? '').trim().toLowerCase();
      if (email.isEmpty) return;
      final db = await _db;
      final rows = await db.query('user_permissions',
          where: 'user_email = ?', whereArgs: [email], limit: 1);
      final isOwner = await isWorkspaceOwner();
      final role = roleCode ?? (isOwner ? 'admin' : null);
      final now = DateTime.now().millisecondsSinceEpoch;
      final ws = (st['sync.workspaceId'] ?? '').toString();
      if (rows.isEmpty) {
        if (role == null) return; // لا نخترع دوراً لعضو عادي.
        final admin = role == 'admin' || role == 'agent';
        await db.insert(
          'user_permissions',
          {
            'user_email': email,
            'store_id': ws,
            'role': role,
            'can_discount': admin ? 1 : 0,
            'can_delete_tx': admin ? 1 : 0,
            'can_view_reports': admin ? 1 : 0,
            'can_manage_items': admin ? 1 : 0,
            'is_active': 1,
            'updated_at': now,
          },
          conflictAlgorithm: ConflictAlgorithm.ignore,
        );
        return;
      }
      final row = rows.first;
      final patch = <String, Object?>{};
      // المالك المُعطَّل أو بلا دور يُرمَّم فوراً.
      if (role == 'admin') {
        if ((row['is_active'] as int? ?? 0) != 1) patch['is_active'] = 1;
        if ('${row['role'] ?? ''}'.trim().isEmpty) patch['role'] = 'admin';
      }
      if (patch.isNotEmpty) {
        patch['updated_at'] = now;
        await db.update('user_permissions', patch,
            where: 'user_email = ?', whereArgs: [email]);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L8492', e, stackTrace: st);
    }
  }

  /// قراءة مهلة التعديل الذاتي للعضو بالدقائق (الافتراضي: ساعتان = 120 دقيقة).
  Future<int> memberSelfEditGraceMinutes() async {
    try {
      final st = await settings();
      return parseMemberSelfEditGraceMinutes(st[kMemberSelfEditGraceMinutesKey]);
    } catch (_) {
      return kDefaultMemberSelfEditGraceMinutes;
    }
  }

  /// فحص أهلية العضو الحالي لتعديل عملية محددة ضمن المهلة الزمنية وقبل إقفال الوردية.
  Future<SelfEditEvaluation> evaluateSelfEditForTx(
    int txId, {
    DateTime? now,
  }) async {
    final db = await _db;
    final rows = await db.query(
      'transactions',
      columns: const <String>[
        'id',
        'created_by_user_id',
        'created_at',
        'shift_id',
        'doc_kind',
        'original_tx_id',
        'deleted_at',
      ],
      where: 'id = ?',
      whereArgs: [txId],
      limit: 1,
    );
    if (rows.isEmpty) {
      return const SelfEditEvaluation.deny(
        'tx_not_found',
        'العملية غير موجودة.',
      );
    }
    final r = rows.first;
    final createdBy = (r['created_by_user_id'] as num?)?.toInt();
    final createdAt =
        DateTime.tryParse('${r['created_at'] ?? ''}') ?? DateTime.fromMillisecondsSinceEpoch(0);
    final shiftId = (r['shift_id'] as num?)?.toInt();
    var isShiftClosed = false;
    if (shiftId != null) {
      try {
        final sRows = await db.query(
          'work_shifts',
          columns: const <String>['status'],
          where: 'id = ?',
          whereArgs: [shiftId],
          limit: 1,
        );
        if (sRows.isNotEmpty) {
          isShiftClosed =
              '${sRows.first['status'] ?? ''}'.trim().toLowerCase() == 'closed';
        }
      } catch (e, st) {
        DiagnosticLogger.instance
            .recordError('repo.evaluateSelfEditForTx', e, stackTrace: st);
      }
    }
    final activeOp = await activeShiftOperatorUser();
    final currentUid = activeOp?.id ?? await _effectiveActorUserId(executor: db);
    final graceMin = await memberSelfEditGraceMinutes();
    return evaluateMemberSelfEdit(
      graceMinutes: graceMin,
      createdByUserId: createdBy,
      currentUserId: currentUid,
      createdAt: createdAt,
      isShiftClosed: isShiftClosed,
      docKind: '${r['doc_kind'] ?? ''}',
      originalTxId: '${r['original_tx_id'] ?? ''}',
      deletedAt: '${r['deleted_at'] ?? ''}',
      now: now,
    );
  }

  /// يمنع المستخدم غير المصرّح من إجراء حُرج. المدير يمر دائمًا.
  Future<void> _ensureCan(String perm) async {
    _ensureNotVisitMode();
    final allowed = await can(perm).timeout(
      const Duration(seconds: 3),
      onTimeout: () => false,
    );
    if (!allowed) {
      throw StateError(
          'ليس لديك صلاحية لهذا الإجراء أو تعذّر التحقق منها. أعد المحاولة.');
    }
  }

  /// يفرض أن الإجراء الإداري/السيادي (الأجهزة، الأدوار، الدعوات) يتم من جهاز المالك فقط.
  Future<void> _ensureOwnerDeviceForManagement() async {
    _ensureNotVisitMode();
    await _ensureCan('manage_users');
    if (!(await isWorkspaceOwner())) {
      throw StateError('إدارة الأجهزة والمجموعة متاحة لمالك المنشأة فقط.');
    }
  }

  /// Failure to verify identity never grants privileges (fail closed).
  Future<bool> can(String perm) async {
    try {
      if (perm == 'manage_warehouses' &&
          await isWorkspaceOwner().timeout(const Duration(seconds: 2))) {
        return true;
      }
      final me = await currentUser().timeout(const Duration(seconds: 2));
      return me != null && me.active && me.can(perm);
    } catch (_) {
      return false;
    }
  }

  /// حماية المدير الوحيد.
  Future<void> _guardSingleAdmin(AppUser? existing, AppUser updated) async {
    if (existing != null &&
        existing.role == UserRole.admin &&
        updated.role != UserRole.admin) {
      final all = await users();
      final admins = all.where((u) => u.role == UserRole.admin).toList();
      if (admins.length <= 1) {
        throw StateError('لا يمكن إزالة صلاحية المدير الوحيد.');
      }
    }
  }

  Future<int> saveUser(AppUser u) async {
    _ensureNotVisitMode();
    final db = await _db;
    AppUser? existing;
    if (u.id != null) {
      final r = await db.query('users', where: 'id = ?', whereArgs: [u.id]);
      if (r.isNotEmpty) existing = AppUser.fromMap(r.first);
    }

    final allUsers = await users();

    // نحدد الدور بصرامة: إذا لم يحدد يُفرض دور مقيد كاشير
    var effective = u;
    if (effective.permissions.isEmpty) {
      effective = effective.copyWith(permissions: defaultPerms(effective.role));
    }
    final isFirstBootstrap = allUsers.isEmpty;
    if (isFirstBootstrap && u.role != UserRole.admin) {
      effective = u.copyWith(
        role: UserRole.admin,
        permissions: defaultPerms(UserRole.admin),
      );
    }
    await _guardSingleAdmin(existing, effective);

    // تحصين حساب المدير والمستخدم الحالي: قفل الدور ومنع إيقاف «حساب نشط»
    final currentOp = isFirstBootstrap ? null : await activeShiftOperatorUser();
    if (existing != null && existing.role == UserRole.admin) {
      if (effective.role != UserRole.admin) {
        throw StateError('لا يمكن تغيير دور حساب المدير.');
      }
      if (!effective.active) {
        throw StateError('لا يمكن إيقاف حساب المدير.');
      }
    }
    if (existing != null &&
        !effective.active &&
        currentOp?.id != null &&
        currentOp!.id == existing.id) {
      throw StateError('لا يمكن إيقاف الحساب النشط حالياً.');
    }

    // فحص الصلاحية: يسمح للمستخدم بتعديل بياناته غير الحساسة (الاسم/PIN/وقت الدوام) فقط؛
    // وأي إضافة أو تعديل لمستخدم آخر أو تغيير للدور/الجهاز/التفعيل يتطلب جهاز المالك.
    final ownDevId = (_deviceId ?? '').trim().isNotEmpty
        ? _deviceId!.trim()
        : (await settings())['sync.deviceId']?.trim() ?? '';
    final targetDev = effective.deviceId.trim().isNotEmpty
        ? effective.deviceId.trim()
        : ownDevId;
    if (effective.id == null &&
        effective.deviceId.trim().isEmpty &&
        targetDev.isNotEmpty) {
      effective = effective.copyWith(deviceId: targetDev);
    }
    final oldTargetDev = existing == null
        ? null
        : (existing.deviceId.trim().isNotEmpty
            ? existing.deviceId.trim()
            : ownDevId);
    final isSelfUpdate = existing != null &&
        currentOp?.id != null &&
        existing.id == currentOp!.id;
    final isPrivilegedMutation = existing == null ||
        !isSelfUpdate ||
        effective.role != existing.role ||
        effective.active != existing.active ||
        (oldTargetDev != null && targetDev != oldTargetDev) ||
        effective.canApplyDiscount != existing.canApplyDiscount ||
        !mapEquals(effective.permissions, existing.permissions);
    if (!isFirstBootstrap && isPrivilegedMutation) {
      await _ensureOwnerDeviceForManagement();
    }

    // فرض الحد الأقصى: مستخدمان اثنان فقط لكل جهاز (الأساسي + مستخدم إضافي واحد بمقعد جهاز واحد)
    if (!isFirstBootstrap &&
        (effective.id == null || oldTargetDev != targetDev)) {
      final otherDeviceAssignedUids = <int>{};
      final targetDeviceAssignedUids = <int>{};
      try {
        final devRows = await db.query('devices', columns: ['id', 'user_id']);
        for (final r in devRows) {
          final dId = '${r['id'] ?? ''}'.trim();
          final uId = (r['user_id'] as num?)?.toInt();
          if (uId == null) continue;
          if (targetDev.isNotEmpty && dId == targetDev) {
            targetDeviceAssignedUids.add(uId);
          } else if (dId.isNotEmpty && dId != targetDev) {
            otherDeviceAssignedUids.add(uId);
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L8631', e, stackTrace: st);
      }
      final modeForCap = await workspaceMode();
      final isOwnerForCap = await isWorkspaceOwner();
      final isOwnOwnerCapTarget = (modeForCap != 'member' || isOwnerForCap) &&
          (targetDev.isEmpty || (ownDevId.isNotEmpty && targetDev == ownDevId));
      final countOnDevice = allUsers.where((other) {
        if (other.id != null && other.id == effective.id) return false;
        final oDev = other.deviceId.trim();
        final isAssignedToOther =
            other.id != null && otherDeviceAssignedUids.contains(other.id!);
        if (targetDev.isEmpty) {
          return oDev.isEmpty && !isAssignedToOther;
        }
        if (oDev == targetDev) return true;
        if (oDev.isEmpty && targetDev == ownDevId) {
          if (!isAssignedToOther &&
              (other.isMe ||
                  (other.id != null &&
                      targetDeviceAssignedUids.contains(other.id!)))) {
            return true;
          }
        }
        // احتساب الحساب الأساسي للمدير/المالك ضمن مقعد جهازه إذا كان device_id فارغاً (حالة ما قبل الربط).
        if (isOwnOwnerCapTarget &&
            other.role == UserRole.admin &&
            !isAssignedToOther &&
            oDev.isEmpty) {
          return true;
        }
        return false;
      }).length;
      if (countOnDevice >= 2) {
        throw StateError(
          'الحد الأقصى هو مستخدمان اثنان فقط لكل جهاز (بمقعد جهاز واحد).',
        );
      }
    }

    // تعمية رمز PIN دائماً عند الحفظ إن لم يكن معمّى مسبقاً (v2$ / SHA-256)
    final rawPin = effective.pin.trim();
    if (rawPin.isNotEmpty &&
        !rawPin.startsWith('v2\$') &&
        !RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(rawPin)) {
      effective = effective.copyWith(pin: Security.hash(rawPin));
    } else if (rawPin != effective.pin) {
      effective = effective.copyWith(pin: rawPin);
    }

    final wsModeNow = await workspaceMode();
    final isOwnerNow = await isWorkspaceOwner();

    // (W-1 ذرّية) صف المستخدم وعملية مزامنته وصف الصلاحيات المطابق في
    // معاملة واحدة — لا يُنشأ مستخدم بلا صلاحيات (أو بلا عملية تُبلّغ
    // بقية الأجهزة) إذا انقطعت الكهرباء بين الكتابتين.
    late final int id;
    await db.transaction((txn) async {
      final rec = await newRecorder(txn);
      if (effective.id == null) {
        final map = effective.toMap();
        if (allUsers.isEmpty) map['is_me'] = 1;
        final newId = newGlobalId();
        map['id'] = newId;
        final inserted = await txn.insert('users', map);
        id = inserted == 0 ? newId : inserted;
        // (Fix 3) أجهزة الأعضاء غير المالكين لا تبث عمليات EntityKind.user السيادية للسحابة.
        if (isOwnerNow) {
          await rec.record(
            entityType: EntityKind.user,
            entityId: '$id',
            opType: OpKind.create,
            payload: map..['id'] = id,
          );
        }
      } else {
        id = effective.id!;
        final map = effective.toMap();
        if (existing != null) {
          map['is_me'] = existing.isMe ? 1 : 0;
        }
        await txn.update('users', map, where: 'id = ?', whereArgs: [id]);
        // (Fix 3) أجهزة الأعضاء غير المالكين لا تبث عمليات EntityKind.user السيادية للسحابة.
        if (isOwnerNow) {
          await rec.record(
            entityType: EntityKind.user,
            entityId: '$id',
            opType: OpKind.update,
            payload: map,
          );
        }
      }
      // ══ إنشاء/تحديث صف الصلاحيات المطابق في user_permissions (يُتخطّى لبريد محلي وهمي على أجهزة الأعضاء) ══
      final hasRealEmail = effective.email.trim().isNotEmpty;
      if (isOwnerNow || wsModeNow != 'member' || hasRealEmail) {
        try {
          final wsId = requireWorkspaceId;
          final email = hasRealEmail
              ? effective.email.trim().toLowerCase()
              : 'user_$id@$wsId.local';
          await upsertUserPermission(
            email: email,
            role: effective.role.code,
            userId: id,
            canDiscount: effective.role == UserRole.admin ||
                effective.role == UserRole.agent ||
                (effective.permissions['can_discount'] ?? false) ||
                effective.canApplyDiscount,
            canDeleteTx: effective.role == UserRole.admin ||
                (effective.permissions['delete_tx'] ?? false),
            canViewReports: effective.role == UserRole.admin ||
                (effective.permissions['view_reports'] ?? false),
            canManageItems: effective.role == UserRole.admin ||
                (effective.permissions['edit_tx'] ?? false),
            isActive: effective.active,
            sync: isOwnerNow || wsModeNow != 'member',
            executor: txn,
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L8727', e, stackTrace: st);
        }
      }
    });
    await logActivity(
        effective.id == null
            ? 'إضافة مستخدم: ${effective.name}'
            : 'تعديل مستخدم: ${effective.name}',
        'user',
        '$id');
    return id;
  }

  /// التحقق من وجود كلمة مرور احتياطية للمنشأة/المالك عند غياب PIN على حساب إداري.
  Future<bool> hasAdminFallbackPassword() async {
    try {
      final st = await settings();
      final h1 = (st['password_hash'] ?? '').trim();
      final h2 = (st['account.passwordHash'] ?? '').trim();
      if (h1.isNotEmpty || h2.isNotEmpty) return true;
      final wsId = requireWorkspaceId.trim();
      if (wsId.isNotEmpty &&
          (await AccountWorkspace.verifyLocalWorkspacePassword(wsId, '__probe__')) !=
              null) {
        return true;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L8752', e, stackTrace: st);
    }
    return false;
  }

  /// التحقق من كلمة مرور الحساب/المنشأة البديلة.
  Future<bool> verifyAdminFallbackPassword(String secret) async {
    final clean = secret.trim();
    if (clean.isEmpty) return false;
    try {
      final st = await settings();
      for (final key in const ['password_hash', 'account.passwordHash']) {
        final h = (st[key] ?? '').trim();
        if (h.isNotEmpty && Security.verifySecret(clean, h)) {
          return true;
        }
      }
      final wsId = requireWorkspaceId.trim();
      if (wsId.isNotEmpty &&
          await AccountWorkspace.verifyLocalWorkspacePassword(wsId, clean) == true) {
        return true;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L8773', e, stackTrace: st);
    }
    return false;
  }

  Future<void> deleteUser(int id) async {
    _ensureNotVisitMode();
    await _ensureOwnerDeviceForManagement();
    final db = await _db;
    final r = await db.query('users', where: 'id = ?', whereArgs: [id]);
    if (r.isNotEmpty) {
      final victim = AppUser.fromMap(r.first);
      if (victim.role == UserRole.admin) {
        final all = await users();
        if (all.where((u) => u.role == UserRole.admin).length <= 1) {
          throw StateError('لا يمكن حذف المدير الوحيد.');
        }
      }
      final me = await currentUser();
      if (me?.id == id) {
        throw StateError('لا يمكن حذف الحساب المستخدم حاليًا.');
      }
    }
    // Soft-delete بدلاً من الحذف النهائي (للمزامنة) — الحذف وعملية
    // المزامنة في معاملة واحدة (W-1): لا يختفي مستخدم محلياً ويبقى
    // حياً لدى بقية الأجهزة (أو العكس).
    final now = DateTime.now().toIso8601String();
    await db.transaction((txn) async {
      await txn.update(
        'users',
        {'deleted_at': now, 'active': 0, 'updated_at': now},
        where: 'id = ?',
        whereArgs: [id],
      );
      await queueOperation(
        entityType: EntityKind.user,
        entityId: '$id',
        opType: OpKind.delete_,
        payload: {'id': id, 'deleted_at': now},
        executor: txn,
      );
    });
    await logActivity('حذف مستخدم', 'user', '$id');
  }

  /// يعيّن المشغّل النشط محلياً في الذاكرة و`sync_meta` دون المساس بهوية `is_me` الخاصة بمقعد الجهاز.
  Future<void> setCurrentUser(int id) async {
    _ensureNotVisitMode();
    final u = await userById(id);
    if (u == null) {
      throw StateError('المستخدم المطلوب غير موجود.');
    }
    await _validateOperatorTargetForDevice(u);
    final db = await _db;
    _activeOperatorUserId = id;
    _currentUserId = id;
    try {
      await db.insert(
        'sync_meta',
        {'key': _kActiveOperatorMetaKey, 'value': '$id'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L8834', e, stackTrace: st);
    }
  }

  // ==================== إدارة الأجهزة ====================

  /// قائمة الأجهزة المرتبطة بالـ workspace مع اسم المستخدم الموكّل لكل جهاز.
  Future<List<Map<String, Object?>>> devices() async {
    await _ensureOwnerDeviceForManagement(); // للمالك فقط.
    final db = await _db;
    final ws = requireWorkspaceId;
    try {
      await db.update('devices', {'workspace_id': ws},
          where: "COALESCE(workspace_id, '') = '' OR workspace_id = 'default'");
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L8847', e, stackTrace: st);
    }
    try {
      final whereClause = (ws.isEmpty || ws == 'default')
          ? "(d.workspace_id = 'default' OR COALESCE(d.workspace_id, '') = '')"
          : "d.workspace_id = ?";
      return await db.rawQuery(
        '''
        SELECT d.*, u.name AS user_name, u.role AS user_role
        FROM devices d
        LEFT JOIN users u ON u.id = d.user_id
        WHERE $whereClause
        ORDER BY
          CASE WHEN COALESCE(d.revoked_at,'') = '' THEN 0 ELSE 1 END,
          d.last_seen_at DESC
      ''',
        (ws.isEmpty || ws == 'default') ? const <Object>[] : [ws],
      );
    } catch (_) {
      return const [];
    }
  }

  /// (دفعة 56) «حذف نهائي من السجل» لجهاز مطرود/محظور: يمحو سجل الجهاز
  /// من devices ويحذف مستخدم الظل المرتبط به إن لم يعد أي جهاز آخر
  /// يستعمله (تنظيف الحسابات اليتيمة). للمدير فقط، ولا يُحذف جهاز نشط.
  Future<void> purgeDeviceRecord(String deviceId) async {
    await _ensureOwnerDeviceForManagement();
    final db = await _db;
    final rows = await db.query('devices',
        where: 'id = ?', whereArgs: [deviceId], limit: 1);
    if (rows.isEmpty) return;
    final row = rows.first;
    // (الثابت الوحيد) جهاز مالك المساحة: هويته هي هوية المؤسسة نفسها —
    // لا يُمسّ بأي حال، حتى من المالك نفسه.
    if (((row['is_owner'] ?? 0) as int) == 1) {
      throw StateError('لا يمكن حذف سجل جهاز مالك المساحة.');
    }
    // (صمام أمان) لا حذف للجهاز الذي يعمل عليه المستخدم الآن.
    final own = await ownDeviceRow();
    if (own != null && '${own['id']}' == deviceId) {
      throw StateError('لا يمكن حذف جهازك الحالي.');
    }
    // (المدير يمسح ما يشاء) بلا شرط «مطرود/محظور»: الأجهزة النشطة
    // والقديمة والوهمية (DEV-*) كلها قابلة للمسح النهائي بضغطة واحدة —
    // الشرط القديم ترك أجهزةً غير قابلة للحذف نهائياً في السجل.
    final uid = row['user_id'] as int?;
    await db.transaction((txn) async {
      await txn.delete('devices', where: 'id = ?', whereArgs: [deviceId]);
      if (uid != null) {
        // مستخدم الظل يُحذف فقط إن لم يبق جهاز آخر مرتبطاً به
        // ولم يكن حساباً حقيقياً مستخدَماً حالياً.
        final still = await txn.query('devices',
            where: 'user_id = ?', whereArgs: [uid], limit: 1);
        if (still.isEmpty) {
          await txn.delete('users',
              where: 'id = ? AND is_me <> 1', whereArgs: [uid]);
        }
      }
    });
    await logActivity('حذف نهائي لجهاز من السجل', 'device', deviceId);
  }

  /// (دفعة 56) قائمة معرفات الأجهزة المطرودة — لزر «تنظيف المطرودين».
  Future<List<String>> expelledDeviceIds() async {
    await _ensureOwnerDeviceForManagement();
    final db = await _db;
    final rows = await db.query('devices',
        columns: ['id'],
        where: "COALESCE(expelled_at,'') <> '' AND COALESCE(is_owner,0) <> 1");
    return [for (final r in rows) '${r['id']}'];
  }

  /// تعيين/تغيير المستخدم (والصلاحيات) المرتبط بجهاز.
  Future<void> assignDeviceUser(String deviceId, int? userId) async =>
      assignDeviceToUser(deviceId, userId);

  /// (دفعة 57) توحيد مسار الهوية: ربط الجهاز بمستخدم أصبح معاملة واحدة
  /// تُحدّث السجل وتبثّ عملية device متزامنة — لا انفصال بعد اليوم بين
  /// «الجهاز المربوط» و«دور المستخدم» عبر الأجهزة.
  Future<void> assignDeviceToUser(String deviceId, int? userId) =>
      setDeviceIdentity(deviceId, userId: userId, assignUser: true);

  /// يضبط صلاحيات جهاز عضو بدقة: يُنشئ/يحدّث المستخدم المرتبط بالجهاز بالدور
  /// ومجموعة الصلاحيات المحددة، ثم يزامن التغيير لبقية الأجهزة.
  /// للمدير (owner) فقط. (دفعة 57) غلاف رقيق حول setDeviceIdentity.
  Future<void> setDevicePermissions(
    String deviceId,
    UserRole role,
    Set<String> perms,
  ) =>
      setDeviceIdentity(deviceId, role: role, perms: perms);

  /// (دفعة 57) المعاملة الموحّدة الموثوقة لهوية الجهاز: ربط مستخدم
  /// و/أو ضبط دور+صلاحيات في معاملة SQLite واحدة، ثم بثّ عمليات
  /// المزامنة الناتجة — تعالج انفصال assignDeviceUser/setDevicePermissions
  /// الذي كان يسمح بحالة وسيطة غير متسقة بين الأجهزة.
  Future<void> setDeviceIdentity(
    String deviceId, {
    int? userId,
    bool assignUser = false,
    UserRole? role,
    Set<String>? perms,
  }) async {
    await _ensureOwnerDeviceForManagement();
    final db = await _db;
    final cleanDevId = deviceId.trim();
    final coOwners = await coOwnerDeviceIds();
    if (cleanDevId == _deviceId || coOwners.contains(cleanDevId)) {
      throw StateError('لا يمكن تغيير دور جهاز المالك أو الأجهزة المرتبطة بحساب المدير.');
    }
    final targetDevRow = await db.query(
      'devices',
      columns: ['is_owner'],
      where: 'id = ?',
      whereArgs: [cleanDevId],
      limit: 1,
    );
    if (targetDevRow.isNotEmpty &&
        ((targetDevRow.first['is_owner'] as num?)?.toInt() ?? 0) == 1) {
      throw StateError('لا يمكن تغيير دور جهاز المالك أو وضعه كوكيل.');
    }
    // حظر ربط جهاز عضو بحساب مدير النظام الرئيسي
    if (assignUser && userId != null) {
      final u = await db.query('users', where: 'id = ?', whereArgs: [userId], limit: 1);
      if (u.isNotEmpty) {
        final isMe = (u.first['is_me'] as int? ?? 0) == 1;
        final uRole = u.first['role'] as String? ?? '';
        if (isMe || uRole == UserRole.admin.code) {
          throw StateError('لا يمكن ربط جهاز عضو بحساب مدير النظام الرئيسي.');
        }
      }
    }
    if (role == null) {
      // مسار الربط فقط (بدون تعديل دور).
      if (!assignUser) return;
      final now = DateTime.now().toIso8601String();
      await db.transaction((txn) async {
        await txn.update(
          'devices',
          {
            'user_id': userId,
            'paired_by': _currentUserId,
            'updated_at': now,
            if (userId != null) 'is_paired': 1,
          },
          where: 'id = ?',
          whereArgs: [deviceId],
        );
      });
      return;
    }
    await _setDeviceRoleAndPerms(deviceId, role, perms ?? const {},
        overrideUserId: assignUser ? userId : null);
  }

  Future<void> _setDeviceRoleAndPerms(
    String deviceId,
    UserRole role,
    Set<String> perms, {
    int? overrideUserId,
  }) async {
    // دور «مدير النظام» لا يُمنح لأي عضو إطلاقاً — الوكيل هو أعلى دور
    // يمكن للمدير منحه (يقوم بعمله أثناء غيابه).
    if (role == UserRole.admin) {
      throw StateError(
        'لا يمكن منح دور المدير لأي عضو — امنح دور «وكيل المدير» بدلاً منه.',
      );
    }
    final db = await _db;
    final dev = await db.query(
      'devices',
      where: 'id = ?',
      whereArgs: [deviceId],
      limit: 1,
    );
    if (dev.isEmpty) throw StateError('الجهاز غير موجود.');
    final coOwners = await coOwnerDeviceIds();
    if (((dev.first['is_owner'] as num?)?.toInt() ?? 0) == 1 ||
        deviceId == _deviceId ||
        coOwners.contains(deviceId)) {
      throw StateError('لا يمكن خفض رتبة جهاز المالك أو وضعه كوكيل.');
    }
    final devName = (dev.first['name'] as String?)?.trim().isNotEmpty == true
        ? (dev.first['name'] as String)
        : 'جهاز';
    int? uid = overrideUserId ?? dev.first['user_id'] as int?;

    // ══ حماية سيادية مطلقة لمستخدم المدير والمالك ══
    // إذا كان uid يشير إلى مستخدم المدير (is_me = 1) أو إلى المستخدم الحالي للمالك،
    // فممنوع نهائياً تعديله أو خفض رتبته أو ربطه بجهاز عضو!
    // نقوم بفصل الجهاز العضو فوراً في مستخدم مستقل مخصص له.
    if (uid != null) {
      final existingU = await db.query('users', where: 'id = ?', whereArgs: [uid], limit: 1);
      if (existingU.isNotEmpty) {
        final isMe = (existingU.first['is_me'] as int? ?? 0) == 1;
        final uRole = existingU.first['role'] as String? ?? '';
        if (isMe || uRole == UserRole.admin.code || uid == _currentUserId) {
          uid = null; // نفصل الجهاز لإنشاء مستخدم عضو مخصص ولا نلمس مستخدم المدير أبداً
        }
      }
    }

    final now = DateTime.now().toIso8601String();
    // المدير يأخذ كل الصلاحيات دائمًا؛ الأعضاء (بمن فيهم الوكيل) لا يُمنحون manage_users.
    final effectivePerms = role == UserRole.admin
        ? kPerms.map((p) => p.key).toSet()
        : (Set<String>.from(perms)..remove('manage_users'));
    final sortedPermsList = effectivePerms.toList()..sort();
    final permStr = sortedPermsList.join(',');

    await db.transaction((txn) async {
      final baseUserMap = <String, Object?>{
        'name': devName,
        'role': role.code,
        'permissions': permStr,
        'device_id': deviceId,
        'is_me': 0,
        'active': 1,
        'workspace_id': requireWorkspaceId,
        'deleted_at': '',
        'updated_at': now,
      };
      Future<int?> findReusableDeviceUserId() async {
        final boundRows = await txn.query(
          'users',
          columns: ['id'],
          where:
              "device_id = ? AND COALESCE(is_me, 0) = 0 AND role != ? AND COALESCE(deleted_at, '') = ''",
          whereArgs: [deviceId, UserRole.admin.code],
          orderBy: 'updated_at DESC, id ASC',
          limit: 1,
        );
        if (boundRows.isEmpty) return null;
        final candidate = (boundRows.first['id'] as num?)?.toInt();
        if (candidate == null) return null;
        final shared = await txn.query(
          'devices',
          columns: ['id'],
          where: 'user_id = ? AND id <> ?',
          whereArgs: [candidate, deviceId],
          limit: 1,
        );
        return shared.isEmpty ? candidate : null;
      }

      if (uid == null) {
        final reusable = await findReusableDeviceUserId();
        if (reusable != null) {
          uid = reusable;
          await txn.update('users', baseUserMap,
              where: 'id = ?', whereArgs: [uid]);
        } else {
          uid = newGlobalId();
          await txn.insert('users', {
            ...baseUserMap,
            'id': uid,
            'pin': '',
            'password': '',
            'created_at': now,
          });
        }
      } else {
        final ex = await txn.query('users',
            where: 'id = ?', whereArgs: [uid], limit: 1);
        final isMe = ex.isNotEmpty && (ex.first['is_me'] as int? ?? 0) == 1;
        final curRole = ex.isNotEmpty ? ex.first['role'] as String? ?? '' : '';
        final sharedWithOther = await txn.query(
          'devices',
          columns: ['id'],
          where: 'user_id = ? AND id <> ?',
          whereArgs: [uid, deviceId],
          limit: 1,
        );
        if (ex.isEmpty ||
            isMe ||
            curRole == UserRole.admin.code ||
            sharedWithOther.isNotEmpty) {
          final reusable = await findReusableDeviceUserId();
          if (reusable != null) {
            uid = reusable;
            await txn.update('users', baseUserMap,
                where: 'id = ?', whereArgs: [uid]);
          } else {
            uid = newGlobalId();
            await txn.insert('users', {
              ...baseUserMap,
              'id': uid,
              'pin': '',
              'password': '',
              'created_at': now,
            });
          }
        } else {
          await txn.update('users', baseUserMap,
              where: 'id = ?', whereArgs: [uid]);
        }
      }
      await txn.update(
          'devices', {'user_id': uid, 'updated_at': now, 'is_paired': 1},
          where: 'id = ?', whereArgs: [deviceId]);
    });

    // مزامنة المستخدم المحدّث لبقية الأجهزة.
    final urow =
        await db.query('users', where: 'id = ?', whereArgs: [uid], limit: 1);
    if (urow.isNotEmpty) {
      if (await isWorkspaceOwner()) {
        await queueOperation(
          entityType: EntityKind.user,
          entityId: '$uid',
          opType: OpKind.update,
          payload: Map<String, Object?>.from(urow.first),
        );
      }
      // (3.70) جسر RBAC: تحديث صف user_permissions دائماً (بالمعرف أو البريد)
      // ومسح أي صفوف قديمة لنفس user_id لضمان تطابق الصلاحيات الفورية.
      final rawEm = '${urow.first['email'] ?? ''}'.trim().toLowerCase();
      final effectiveEm = rawEm.isNotEmpty ? rawEm : 'user_$uid@local';
      try {
        await db.delete(
          'user_permissions',
          where: 'user_id = ? AND user_email != ?',
          whereArgs: [uid, effectiveEm],
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L9131', e, stackTrace: st);
      }
      await upsertUserPermission(
        email: effectiveEm,
        userId: uid,
        role: role.code,
        canDiscount: roleGrantsAdvanced(role) || effectivePerms.contains('edit_tx'),
        canDeleteTx: effectivePerms.contains('delete_tx'),
        canViewReports: effectivePerms.contains('view_reports'),
        canManageItems: roleGrantsAdvanced(role) || effectivePerms.contains('edit_tx'),
      );
    }

    // بث التغيير فوراً إلى السجل السحابي في Firebase RTDB لضمان استلام العضو له مباشرة
    try {
      final stCloud = await settings();
      final cUrl = effectiveBackendUrl(stCloud['cloudBackendUrl']);
      final cWs = requireWorkspaceId;
      if (cUrl.isNotEmpty && cWs.isNotEmpty && cWs != 'default') {
        unawaited(CloudJoin.syncRoster(this, db, backendUrl: cUrl, workspaceId: cWs));
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L9151', e, stackTrace: st);
    }
  }

  /// هل جهازنا الحالي هو جهاز مالك المساحة (`devices.is_owner = 1`)؟
  Future<bool> _isOwnerDevice(DatabaseExecutor db) async {
    try {
      final id = requireDeviceId;
      final rows = await db.query('devices',
          columns: ['is_owner'], where: 'id = ?', whereArgs: [id], limit: 1);
      return rows.isNotEmpty &&
          ((rows.first['is_owner'] as num?)?.toInt() ?? 0) == 1;
    } catch (_) {
      return false;
    }
  }

  /// إعادة تسمية هذا الجهاز نفسه — متاحة للمستخدم دائماً بلا صلاحيات
  /// (يحدد اسمه الظاهر أعلى القائمة الجانبية والرئيسية).
  /// (3.98.39 / الملاحظة 1) إن كان جهاز المالك: يُرفع الاسم فوراً إلى
  /// هوية المنشأة السحابية (`owner_name`) وطابور مزامنة `profile.owner_name`
  /// حتى لا يعود الاسم القديم من السحابة.
  Future<void> renameSelfDevice(String name) async {
    _ensureNotVisitMode();
    final n = name.trim();
    if (n.isEmpty) return;
    if (_deviceId == null) await initSyncInfra(); // ضمان تسجيل الجهاز أولاً.
    final db = await _db;
    final devId = requireDeviceId;
    final nowUtc = DateTime.now().toUtc().toIso8601String();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    try {
      await db.insert(
        'sync_meta',
        {'key': 'selfRenameAtMs:$devId', 'value': '$nowMs'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L9187', e, stackTrace: st);
    }
    await db.update(
      'devices',
      {'name': n, 'updated_at': nowUtc},
      where: 'id = ?',
      whereArgs: [devId],
    );
    // نحفظه أيضاً في الإعدادات ليبقى الاسم بعد إعادة التسجيل الذاتي.
    await setSetting('sync.deviceName', n);

    final isOwnerDevice = await _isOwnerDevice(db);
    try {
      if (isOwnerDevice) {
        await setSyncedSetting('profile.owner_name', n);
        try {
          await db.update(
            'workspaces',
            {'owner_name': n, 'updated_at': nowUtc},
            where: 'id = ?',
            whereArgs: [requireWorkspaceId],
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L9208', e, stackTrace: st);
        }
        try {
          await db.update(
            'google_auth',
            {'display_name': n, 'updated_at': nowUtc},
            where: 'id = 1',
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L9215', e, stackTrace: st);
        }
      }
      await setSetting('account.name', n);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L9218', e, stackTrace: st);
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(FirebaseAuthRest.prefsUserNameKey, n);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L9222', e, stackTrace: st);
    }

    // تحديث اسم المستخدم الفعلي في جدول users
    final myUser = await currentUser();
    if (myUser != null && myUser.id != null) {
      await db.update('users', {
        'name': n,
        'updated_at': nowUtc,
      }, where: 'id = ?', whereArgs: [myUser.id]);
      // (Note #4) لا تبث أجهزة الأعضاء تعديلاً سيادياً على `users` — تكتفي بالتحديث المحلي
      // وفهرس اسم الجهاز؛ المالك وحده يبث تعديل جدول `users` سحابياً.
      if (isOwnerDevice) {
        final urow = await db.query('users',
            where: 'id = ?', whereArgs: [myUser.id], limit: 1);
        if (urow.isNotEmpty) {
          try {
            await queueOperation(
              entityType: EntityKind.user,
              entityId: '${myUser.id}',
              opType: OpKind.update,
              payload: Map<String, Object?>.from(urow.first),
            );
          } catch (e) {
            DiagnosticLogger.instance.recordError('repository.rename_self_device_queue', e);
          }
        }
      }
    }
    try {
      final stCloud = await settings();
      final cUrl = effectiveBackendUrl(stCloud['cloudBackendUrl']);
      final cWs = requireWorkspaceId;
      if (cUrl.isNotEmpty && cWs.isNotEmpty && cWs != 'default') {
        unawaited(() async {
          try {
            await CloudJoin.pushDeviceNameIndex(
              backendUrl: cUrl,
              workspaceId: cWs,
              deviceId: devId,
              name: n,
              includeSubscription: isOwnerDevice,
            );
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('repo.L9264', e, stackTrace: st);
          }
          try {
            final savedUid = (await FirebaseAuthRest.savedUid(this)).trim();
            if (savedUid.isNotEmpty && !savedUid.startsWith('email:')) {
              final tok = await FirebaseAuthRest.cloudIdToken();
              final root = cUrl.replaceAll(RegExp(r'/+$'), '');
              final encWs = Uri.encodeComponent(cWs);
              final encUid = Uri.encodeComponent(savedUid);
              final uri = Uri.parse(
                tok != null && tok.isNotEmpty
                    ? '$root/workspaces/$encWs/members/$encUid.json?auth=${Uri.encodeComponent(tok)}'
                    : '$root/workspaces/$encWs/members/$encUid.json',
              );
              await http
                  .patch(
                    uri,
                    headers: const {'Content-Type': 'application/json'},
                    body: jsonEncode({
                      'name': n,
                      'device_id': devId,
                      'updated_at': nowUtc,
                    }),
                  )
                  .timeout(const Duration(seconds: 8));
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('repo.L9289', e, stackTrace: st);
          }
          if (isOwnerDevice) {
            try {
              await AccountWorkspace.syncWorkspaceMetaToCloud(this,
                  backendUrl: cUrl);
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('repo.L9294', e, stackTrace: st);
            }
          }
          try {
            await CloudJoin.syncRoster(this, db,
                backendUrl: cUrl, workspaceId: cWs);
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('repo.L9299', e, stackTrace: st);
          }
        }());
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L9302', e, stackTrace: st);
    }
  }

  /// تحديث اسم عضو/جهاز موحّد في جدولَي devices وusers ومزامنته.
  Future<void> renameDevice(String deviceId, String name) async {
    await _ensureOwnerDeviceForManagement();
    final n = name.trim();
    if (n.isEmpty) return;
    if (_deviceId != null && deviceId == _deviceId) {
      await renameSelfDevice(n);
      return;
    }
    final db = await _db;
    final now = DateTime.now().toIso8601String();
    await db.update(
      'devices',
      {'name': n, 'updated_at': now},
      where: 'id = ?',
      whereArgs: [deviceId],
    );
    final devRows = await db.query(
      'devices',
      columns: ['user_id'],
      where: 'id = ?',
      whereArgs: [deviceId],
      limit: 1,
    );
    final uid = devRows.isNotEmpty ? devRows.first['user_id'] as int? : null;
    if (uid != null) {
      await db.update(
        'users',
        {'name': n, 'updated_at': now},
        where: 'id = ? AND COALESCE(is_me, 0) = 0',
        whereArgs: [uid],
      );
      final urow =
          await db.query('users', where: 'id = ?', whereArgs: [uid], limit: 1);
      if (urow.isNotEmpty && await isWorkspaceOwner()) {
        try {
          await queueOperation(
            entityType: EntityKind.user,
            entityId: '$uid',
            opType: OpKind.update,
            payload: Map<String, Object?>.from(urow.first),
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L9347', e, stackTrace: st);
        }
      }
    }
    try {
      final stCloud = await settings();
      final cUrl = effectiveBackendUrl(stCloud['cloudBackendUrl']);
      final cWs = requireWorkspaceId;
      if (cUrl.isNotEmpty && cWs.isNotEmpty && cWs != 'default') {
        unawaited(
            CloudJoin.syncRoster(this, db, backendUrl: cUrl, workspaceId: cWs));
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L9358', e, stackTrace: st);
    }
  }

  /// إلغاء اقتران/حظر جهاز — يمنعه من المزامنة حتى يُعاد اقترانه.
  Future<void> revokeDevice(String deviceId) async {
    await _ensureOwnerDeviceForManagement();
    final db = await _db;
    final now = DateTime.now().toIso8601String();
    int? userId;
    final row = await db.query('devices',
        where: 'id = ?', whereArgs: [deviceId], limit: 1);
    if (row.isNotEmpty) {
      userId = row.first['user_id'] as int?;
    }
    await db.update(
      'devices',
      {
        'revoked_at': now,
        'is_paired': 0,
        'auth_secret': '',
        'pair_token': '',
        'pair_token_exp': '',
        'updated_at': now,
      },
      where: 'id = ?',
      whereArgs: [deviceId],
    );
    if (userId != null) {
      await db.update(
        'users',
        {'active': 0, 'updated_at': now},
        where: 'id = ? AND COALESCE(is_me, 0) = 0',
        whereArgs: [userId],
      );
      try {
        await db.update(
          'user_permissions',
          {'is_active': 0, 'updated_at': DateTime.now().millisecondsSinceEpoch},
          where: 'user_id = ?',
          whereArgs: [userId],
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L9399', e, stackTrace: st);
      }
      try {
        await queueOperation(
          entityType: EntityKind.user,
          entityId: '$userId',
          opType: OpKind.delete_,
          payload: {
            'id': userId,
            'active': 0,
            'revoked_device_id': deviceId,
            'updated_at': now,
          },
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L9412', e, stackTrace: st);
      }
    }
    try {
      await queueOperation(
        entityType: EntityKind.setting,
        entityId: 'deviceRevoked:$deviceId',
        opType: OpKind.settings,
        payload: {'key': 'deviceRevoked:$deviceId', 'value': now},
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L9421', e, stackTrace: st);
    }
    // حذف أي عمليات في قائمة المزامنة لهذا الجهاز حتى لا يرسل شيئًا.
    await db.delete(
      'sync_queue',
      where: 'operation_id IN (SELECT id FROM operations WHERE device_id = ?)',
      whereArgs: [deviceId],
    );
  }

  /// إعادة السماح لجهاز سبق إلغاؤه.
  Future<void> restoreDevice(String deviceId) async {
    await _ensureOwnerDeviceForManagement();
    final db = await _db;
    final now = DateTime.now().toIso8601String();
    final protectedSecret = await SecretStore.protect(generateDeviceSecret());
    await db.transaction((txn) async {
      final row = await txn.query('devices',
          where: 'id = ?', whereArgs: [deviceId], limit: 1);
      final userId = row.isNotEmpty ? (row.first['user_id'] as int?) : null;
      await txn.update(
        'devices',
        {
          'revoked_at': '',
          'expelled_at': '',
          'is_paired': 1,
          'auth_secret': protectedSecret,
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: [deviceId],
      );
      if (userId != null) {
        await txn.update(
          'users',
          {'active': 1, 'deleted_at': '', 'updated_at': now},
          where: 'id = ?',
          whereArgs: [userId],
        );
        final uRow = await txn.query('users',
            where: 'id = ?', whereArgs: [userId], limit: 1);
        if (uRow.isNotEmpty) {
          await queueOperation(
            entityType: EntityKind.user,
            entityId: '$userId',
            opType: OpKind.update,
            payload: Map<String, Object?>.from(uRow.first),
            executor: txn,
          );
        }
      }
      await txn.delete(
        'settings',
        where: 'key IN (?, ?)',
        whereArgs: ['deviceExpelled:$deviceId', 'deviceRevoked:$deviceId'],
      );
      await txn.delete(
        'sync_queue',
        where:
            "operation_id IN (SELECT id FROM operations WHERE entity_id IN (?, ?) OR (entity_type = 'user' AND op_type = 'delete' AND payload LIKE ?))",
        whereArgs: [
          'deviceExpelled:$deviceId',
          'deviceRevoked:$deviceId',
          '%$deviceId%',
        ],
      );
      await txn.delete(
        'operations',
        where:
            "entity_id IN (?, ?) OR (entity_type = 'user' AND op_type = 'delete' AND payload LIKE ?)",
        whereArgs: [
          'deviceExpelled:$deviceId',
          'deviceRevoked:$deviceId',
          '%$deviceId%',
        ],
      );
    });
    // تنظيف أوسمة الطرد السحابية وتحديث عقدة الجهاز ونسخة joinSnapshot.json
    // ليتمكن الجهاز المعاد تفعيله من الدخول على بياض (Clean-Slate Re-entry).
    try {
      final st = await settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);
      final ws = requireWorkspaceId;
      if (url.isNotEmpty && ws.isNotEmpty && ws != 'default') {
        final root =
            '${url.replaceAll(RegExp(r'/+$'), '')}/workspaces/${Uri.encodeComponent(ws)}';
        await CloudJoin.deleteNode('$root/evictions/$deviceId.json');
        await CloudJoin.deleteNode('$root/revoked_devices/$deviceId.json');
        await CloudJoin.deleteNode('$root/ejected_devices/$deviceId.json');
        await CloudJoin.deleteNode(
            '$root/settings/deviceExpelled:$deviceId.json');
        await CloudJoin.deleteNode(
            '$root/settings/deviceRevoked:$deviceId.json');
        await CloudJoin.patchJson('$root/roster/$deviceId.json', {
          'revoked_at': '',
          'expelled_at': '',
          'is_paired': 1,
          'status': 'active',
          'reinstated_at': now,
          'updated_at': now,
        });
        await CloudJoin.publishRoster(this);
        await CloudJoin.refreshJoinSnapshot(this);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L9524', e, stackTrace: st);
    }
  }

  // (دفعة 58) حُذفت createPairingToken (اقتران LAN عبر QR بعنوان IP) —
  // الاقتران أصبح سحابياً حصرياً عبر CloudJoin.createInvite (رمز/QR سحابي).

  /// ⛔️ (مُلغى نهائياً بقرار المستخدم) كان يطرد تلقائياً أي جهاز لم يظهر
  /// 30 يوماً — تسبب بطرد أجهزة شرعية «غريبة» عن السجل المحلي.
  /// القاعدة النهائية: لا طرد إلا يدوياً وبقرار صريح من المدير
  /// (expelDevice). الدالة تبقى للتوافق وتعيد قائمة فارغة دائماً.
  Future<List<String>> autoExpireStaleDevices() async {
    return const [];
  }

  /// المدير يطرد جهازًا من المجموعة يدويًا.
  Future<void> expelDevice(String deviceId) async {
    await _ensureOwnerDeviceForManagement();
    final db = await _db;
    final now = DateTime.now().toIso8601String();
    var name = '';
    int? userId;
    final row = await db.query('devices',
        where: 'id = ?', whereArgs: [deviceId], limit: 1);
    if (row.isNotEmpty) {
      name = '${row.first['name'] ?? ''}'.trim();
      userId = row.first['user_id'] as int?;
    }
    // ══ (2026-09-22 — قانون الطرد الكامل) ══
    // الطرد = إزالة العضو من المجموعة إزالةً تامة: لا صف «مُعطّل» يبقى
    // يُعدّ مقعداً أو يظهر جهازاً مرتبطاً. (الوسم القديم ثم الحذف بعده
    // حتى تلتقطه أي دورة مزامنة جارية بأمان.)
    await db.update(
      'devices',
      {
        'revoked_at': now,
        'expelled_at': now,
        'is_paired': 0,
        'auth_secret': '',
        'pair_token': '',
        'pair_token_exp': '',
        'updated_at': now,
      },
      where: 'id = ?',
      whereArgs: [deviceId],
    );
    // تطهير الدردشة: المحادثة الفردية مع الجهاز المطرود تُحذف برسائلها —
    // لا يبقى المطرود في قوائم المحادثات ولا في بيانات الرسائل الوصفية.
    await purgePeerChat(deviceId);
    // حذف الصف نهائياً من سجل أجهزة المجموعة.
    await db.delete('devices', where: 'id = ?', whereArgs: [deviceId]);
    // المستخدم المرتبط يُلغى تفعيله — يُحسب أثره في الدفاتر (عملياته
    // تبقى) لكنه لم يعد عضواً ولا يظهر في قوائم الصلاحيات أو الوكلاء.
    if (userId != null) {
      await db.update(
        'users',
        {'active': 0, 'deleted_at': now, 'updated_at': now},
        where: 'id = ? AND COALESCE(is_me, 0) = 0',
        whereArgs: [userId],
      );
      try {
        await db.update(
          'user_permissions',
          {'is_active': 0, 'updated_at': DateTime.now().millisecondsSinceEpoch},
          where: 'user_id = ?',
          whereArgs: [userId],
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L9590', e, stackTrace: st);
      }
      try {
        if (!await isWorkspaceOwner()) {
          throw StateError('تعديل المستخدمين محصور بالمالك فقط.');
        }
        await queueOperation(
          entityType: EntityKind.user,
          entityId: '$userId',
          opType: OpKind.delete_,
          payload: {
            'id': userId,
            'active': 0,
            'deleted_at': now,
            'expelled_device_id': deviceId,
          },
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L9603', e, stackTrace: st);
      }
    }
    // تعطيل أي مستخدم ظل يتيم يحمل نفس اسم الجهاز المطرود ولا يرتبط بأي جهاز نشط آخر
    if (name.isNotEmpty) {
      try {
        await db.rawUpdate(
          '''
          UPDATE users
          SET active = 0, deleted_at = ?, updated_at = ?
          WHERE name = ?
            AND COALESCE(is_me, 0) = 0
            AND role != 'admin'
            AND NOT EXISTS (
              SELECT 1 FROM devices d
              WHERE d.user_id = users.id
                AND COALESCE(d.revoked_at, '') = ''
                AND COALESCE(d.expelled_at, '') = ''
                AND d.is_paired = 1
            )
          ''',
          [now, now, name],
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L9625', e, stackTrace: st);
      }
    }
    // إلغاء أي عمليات مزامنة معلقة قد تعيد رفع سجل الجهاز المزال أو إنشائه
    try {
      await db.delete(
        'sync_queue',
        where:
            "operation_id IN (SELECT id FROM operations WHERE (entity_type = 'device' AND entity_id = ?) OR (entity_type = 'user' AND op_type != 'delete' AND entity_id = ?))",
        whereArgs: [deviceId, '${userId ?? ''}'],
      );
      await db.delete(
        'operations',
        where:
            "(entity_type = 'device' AND entity_id = ?) OR (entity_type = 'user' AND op_type != 'delete' AND entity_id = ?)",
        whereArgs: [deviceId, '${userId ?? ''}'],
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L9641', e, stackTrace: st);
    }
    // حفظ وسم الطرد محلياً في جدول الإعدادات لمنع إعادة إدراج العضو المطرود من نسخة سحابية قديمة في syncRoster
    try {
      await setSetting('deviceExpelled:$deviceId', now);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L9645', e, stackTrace: st);
    }
    try {
      await queueOperation(
        entityType: EntityKind.setting,
        entityId: 'deviceExpelled:$deviceId',
        opType: OpKind.settings,
        payload: {'key': 'deviceExpelled:$deviceId', 'value': now},
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L9653', e, stackTrace: st);
    }
    // أثر تدقيقي: الإزالة تبقى موثقة في السجل.
    try {
      await db.insert('activity', {
        'text':
            'إزالة عضو من المجموعة: ${name.isEmpty ? deviceId : name}',
        'ref_type': 'expel',
        'ref_id': deviceId,
        'user_name': 'المدير',
        'created_at': now,
      });
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L9664', e, stackTrace: st);
    }
  }

  /// يحذف محادثة القرين الفردية (peer:<deviceId>) ورسائلها بالكامل.
  /// تُستدعى عند الطرد/الإلغاء لدى المدير، وعبر مصالحة الـ roster لدى
  /// بقية الأعضاء عندما يصلهم خبر الطرد.
  Future<void> purgePeerChat(String deviceId) async {
    final db = await _db;
    final convs = await db.query(
      'conversations',
      columns: ['id'],
      where: 'title = ?',
      whereArgs: ['peer:$deviceId'],
    );
    for (final c in convs) {
      final cid = c['id'];
      await db
          .delete('messages', where: 'conversation_id = ?', whereArgs: [cid]);
      await db.delete('conversations', where: 'id = ?', whereArgs: [cid]);
    }
  }

  /// ينقل ملكية/إدارة المجموعة لجهاز آخر (يعينه is_owner=1 ويُعيّن له المستخدم
  /// صاحب دور المدير إن لم يكن معيّناً، ويجعل جهازنا الحالي عضواً عادياً بصلاحيات
  /// الدور الذي يختاره المدير السابق أو viewer كافتراضي).
  /// المتطلب: أنا المالك حالياً، والجهاز المستهدف مقترن وغير مطرود/محظور.
  Future<void> transferOwnership(
    String newOwnerDeviceId, {
    String? newUserRoleForMe,
    bool handback = false,
  }) async {
    await _ensureOwnerDeviceForManagement();
    final db = await _db;
    if (_deviceId == null) {
      throw StateError('جهازك غير مُعرَّف — أعد تشغيل التطبيق.');
    }
    if (newOwnerDeviceId == _deviceId) return; // لا شيء يفعله.

    final peer = await db.query(
      'devices',
      where:
          "id = ? AND COALESCE(revoked_at,'') = '' AND COALESCE(expelled_at,'') = ''",
      whereArgs: [newOwnerDeviceId],
      limit: 1,
    );
    if (peer.isEmpty) {
      throw StateError('الجهاز المطلوب غير موجود أو مطرود/محظور.');
    }

    final now = DateTime.now().toIso8601String();
    // (إصلاح التسليم) معرّف مستخدم المالك الجديد — يُرفع خارج المعاملة
    // لتضمينه في العملية السيادية المبثوثة لكل الأجهزة.
    final wasOwnerBeforeHandover = await isWorkspaceOwner();
    if (!wasOwnerBeforeHandover) {
      throw StateError('تعديل المستخدمين محصور بالمالك فقط.');
    }
    int? handoverUserId;
    await db.transaction((txn) async {
      // 1) إلغاء is_owner عن كل الأجهزة.
      await txn.update('devices', {'is_owner': 0});

      // 2) تعيين الجهاز الجديد كمالك، وضمان وجود مستخدم مدير فعلي مربوط به.
      int? newOwnerUserId = peer.first['user_id'] as int?;
      String newOwnerName =
          (peer.first['name'] as String?)?.trim().isNotEmpty == true
              ? peer.first['name'] as String
              : 'المدير';
      if (newOwnerUserId != null) {
        // ارفع المستخدم المربوط إلى مدير إن لم يكن.
        final urows = await txn.query('users',
            where: 'id = ?', whereArgs: [newOwnerUserId], limit: 1);
        if (urows.isNotEmpty) {
          final u = AppUser.fromMap(urows.first);
          if (u.role != UserRole.admin) {
            final perms = defaultPerms(UserRole.admin);
            final permStr =
                perms.entries.where((e) => e.value).map((e) => e.key).join(',');
            await txn.update(
                'users',
                {
                  'role': 'admin',
                  'permissions': permStr,
                  'active': 1,
                  'deleted_at': '',
                  'updated_at': now
                },
                where: 'id = ?',
                whereArgs: [newOwnerUserId]);
          }
        } else {
          newOwnerUserId = null;
        }
      }
      if (newOwnerUserId == null) {
        // أنشئ مستخدم مدير جديدًا خاصًا بالمالك الجديد.
        final adminPerms = defaultPerms(UserRole.admin);
        final permStr = adminPerms.entries
            .where((e) => e.value)
            .map((e) => e.key)
            .join(',');
        final id = newGlobalId();
        await txn.insert('users', {
          'id': id,
          'name': newOwnerName,
          'role': 'admin',
          'pin': '',
          'password': '',
          'permissions': permStr,
          'is_me': 0,
          'active': 1,
          'workspace_id': requireWorkspaceId,
          'deleted_at': '',
          'created_at': now,
          'updated_at': now,
        });
        newOwnerUserId = id;
      }
      handoverUserId = newOwnerUserId;
      await txn.update(
        'devices',
        {
          'is_owner': 1,
          'user_id': newOwnerUserId,
          'paired_by': _currentUserId,
          'revoked_at': '',
          'expelled_at': '',
          'is_paired': 1,
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: [newOwnerDeviceId],
      );

      // 3) جهازي الحالي: أُصبح عضواً عادياً بالدور المطلوب (viewer افتراضيًا).
      final demoteRole = newUserRoleForMe ?? 'viewer';
      final demotePerms = defaultPerms(UserRole.fromCode(demoteRole));
      final demoteStr =
          demotePerms.entries.where((e) => e.value).map((e) => e.key).join(',');
      final myUser = await txn.query(
        'users',
        where: 'id = ?',
        whereArgs: [_currentUserId],
        limit: 1,
      );
      if (myUser.isNotEmpty && _currentUserId != newOwnerUserId) {
        await txn.update(
          'users',
          {
            'role': demoteRole,
            'permissions': demoteStr,
            'is_me': 1, // نظل أنا المستخدم الفعال على جهازنا.
            'active': 1,
            'updated_at': now,
          },
          where: 'id = ?',
          whereArgs: [_currentUserId],
        );
      }
      await txn.update(
        'devices',
        {'is_owner': 0, 'user_id': _currentUserId, 'updated_at': now},
        where: 'id = ?',
        whereArgs: [_deviceId],
      );

      await txn.insert(
        'sync_meta',
        {'key': 'workspaceMode', 'value': 'host'}, // دائماً مدار.
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      // (إصلاح أندرويد 7) العلم الاحتياطي للملكية: يُكتب ذرياً داخل نفس
      // المعاملة — إن غاب صف الجهاز مؤقتاً (سباق مصالحة) تحسم القراءة منه.
      await txn.insert(
        'sync_meta',
        {'key': 'ownerDeviceId', 'value': newOwnerDeviceId},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      // (صمام أمان) بيانات الاسترجاع للمدير السابق: 24 ساعة صلاحية.
      await txn.insert(
        'settings',
        {
          'key': 'ownershipHandover',
          'value': jsonEncode({
            'previous_owner_device_id': _deviceId,
            'new_owner_device_id': newOwnerDeviceId,
            'at': now,
          }),
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      // (W-1 ذرّية) مزامنة تغييرات الأدوار (users) وعلمَي الملكية داخل
      // نفس معاملة النقل — تُنقل الملكية المحلية كاملة أو تتراجع كاملة،
      // فلا يصبح مالك جديد محلياً بينما الأعضاء على أدوار قديمة.
      // تم التحقق المسبق عبر isWorkspaceOwner() قبل فتح المعاملة وتصفير is_owner لتجنب القفل أو التراجع الخاطئ.
      if (!wasOwnerBeforeHandover) {
        throw StateError('تعديل المستخدمين محصور بالمالك فقط.');
      }
      final usersRows = await txn.query('users');
      for (final u in usersRows) {
        await queueOperation(
          entityType: EntityKind.user,
          entityId: '${u['id']}',
          opType: OpKind.update,
          payload: Map<String, Object?>.from(u),
          executor: txn,
        );
      }
      // علِّمة تغيير ملكية تدفع الأعضاء لسحب لقطة منعشة عند المزامنة التالية.
      await txn.insert(
        'settings',
        {'key': 'ownershipEpoch', 'value': now},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await queueOperation(
        entityType: EntityKind.setting,
        entityId: 'ownershipEpoch',
        opType: OpKind.settings,
        payload: {'key': 'ownershipEpoch', 'value': now},
        executor: txn,
      );
      // (إصلاح تسليم الإدارة) العملية السيادية الصريحة: تحمل هوية المالك
      // الجديد (جهازاً ومستخدماً) — الجهاز المستلم يقلب is_owner=1 محلياً
      // فور استلامها عبر السحابة، وبقية الأجهزة تنزع الملكية عن غيره.
      // كانت المشكلة: is_owner لا يصل العضو أبداً لأن مصالحة roster
      // تتجاهل هذا العمود لصفّ الجهاز نفسه، فيبقى المستلم «عضواً» في
      // واجهته رغم ترقية دوره في السجل.
      await queueOperation(
        entityType: EntityKind.setting,
        entityId: 'ownershipTransfer',
        opType: OpKind.settings,
        payload: {
          'key': 'ownershipTransfer',
          'value': jsonEncode({
            'owner_device_id': newOwnerDeviceId,
            'owner_user_id': handoverUserId,
            'previous_owner_device_id': _deviceId,
            if (handback) 'handback': true,
            'at': now,
          }),
        },
        executor: txn,
      );
    });
    // رفع فوري لعقدة المالك الجديد + علم الملكية إلى roster السحابي —
    // حتى الأجهزة التي تصلها المصالحة قبل العمليات ترى الملكية الجديدة.
    try {
      final st = await settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);
      // (فهرس البصمة) تنازل صريح: سجل بصمتنا يُحدَّث بالقوة إلى member —
      // هذه هي الحالة الوحيدة التي يتغير فيها دور المدير المسجل.
      if (url.isNotEmpty) {
        try {
          await DeviceRegistry.upsertBinding(this,
              backendUrl: url, force: true);
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L9910', e, stackTrace: st);
        }
      }
      if (url.isNotEmpty) {
        final ws = await activeWorkspaceId();
        await CloudJoin.pushOwnershipToRoster(
          this,
          backendUrl: url,
          workspaceId: ws,
          newOwnerDeviceId: newOwnerDeviceId,
          previousOwnerDeviceId: _deviceId!,
        );
      }
    } catch (e, st) {
      // الشبكة غائبة الآن: العملية السيادية في الطابور ستوصل التغيير.
      DiagnosticLogger.instance.recordError('repo.c2', e, stackTrace: st);
    }
  }

  /// (استرداد طارئ — 1) «إرجاع الإدارة للمالك السابق»: يستدعيها الجهاز
  /// المالك حالياً (المستلم في تسليم سابق) ليعيد الملكية طواعيةً للمدير
  /// السابق بنقرة واحدة — حتى لو كانت واجهات الإدارة لا تظهر لديه بسبب
  /// مشاكل عرض/توافق (أندرويد قديم). تعتمد transferOwnership نفسها مع
  /// علامة handback تُظهر إشعار «عادت إليك الإدارة» عند المدير السابق.
  Future<String> handbackOwnershipToPreviousOwner() async {
    _ensureNotVisitMode();
    if (!await isWorkspaceOwner()) {
      throw StateError('هذا الجهاز ليس المالك الحالي — لا شيء يُرجَع.');
    }
    final db = await _db;
    // المدير السابق: من ذاكرة آخر نقل وصلنا (prevOwnerDeviceId) أو من
    // حمولة آخر عملية ownershipTransfer مخزنة.
    String prev = '';
    final mem = await db.query('sync_meta',
        where: 'key = ?', whereArgs: ['prevOwnerDeviceId'], limit: 1);
    if (mem.isNotEmpty) prev = '${mem.first['value']}';
    if (prev.isEmpty) {
      final ops = await db.query('operations',
          where: "entity_id = 'ownershipTransfer'",
          orderBy: 'timestamp DESC',
          limit: 5);
      for (final o in ops) {
        try {
          final payload = jsonDecode('${o['payload']}');
          final v = jsonDecode('${payload['value']}');
          final cand = '${v['previous_owner_device_id'] ?? ''}';
          if (cand.isNotEmpty && cand != _deviceId) {
            prev = cand;
            break;
          }
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L9958', e, stackTrace: st);
        }
      }
    }
    if (prev.isEmpty || prev == _deviceId) {
      throw StateError('لا يوجد مدير سابق معروف لإرجاع الإدارة إليه.');
    }
    final rows =
        await db.query('devices', where: 'id = ?', whereArgs: [prev], limit: 1);
    if (rows.isEmpty) {
      throw StateError('جهاز المدير السابق لم يعد ضمن المجموعة.');
    }
    final prevName = '${rows.first['name'] ?? 'المدير السابق'}';
    await transferOwnership(prev, handback: true);
    return prevName;
  }

  /// (استرداد طارئ — 2) الاسترداد السيادي للمنشئ: هل هذا الجهاز هو منشئ
  /// المساحة المسجل سحابياً وليس المالك الحالي؟ (يُظهر خيار الاسترداد).
  Future<bool> creatorRecoveryAvailable() async => false;

  /// (استرداد طارئ — 2) تنفيذ الاسترداد السيادي: جهاز المنشئ يتحقق من
  /// سجله السحابي الدائم ثم يستعيد الملكية محلياً ويبث عملية استرداد
  /// فورية + يحدّث roster السحابي ليصبح Owner مجدداً — دون أي تدخل يدوي
  /// في Firebase.
  Future<void> creatorRecoverOwnership() async {
    _ensureNotVisitMode();
    if (_deviceId == null) {
      throw StateError('جهازك غير مُعرَّف — أعد تشغيل التطبيق.');
    }
    final st = await settings();
    final url = effectiveBackendUrl(st['cloudBackendUrl']);
    if (url.isEmpty) {
      throw StateError('لا يوجد اتصال سحابي مهيأ على هذا الجهاز.');
    }
    final db = await _db;
    final ws = await activeWorkspaceId();
    // توثيق سيادي من السحابة مباشرة (لا من الكاش المحلي): العقدة الدائمة
    // creator.json هي الحكم — أي جهاز آخر يفشل هنا.
    final creator =
        await CloudJoin.fetchCreatorDeviceId(backendUrl: url, workspaceId: ws);
    if (creator.isEmpty) {
      throw StateError('لا يوجد سجل منشئ لهذه المساحة في السحابة.');
    }
    if (creator != _deviceId) {
      throw StateError('هذا الجهاز ليس منشئ مساحة العمل — الاسترداد '
          'السيادي حكر على جهاز المنشئ الأصلي.');
    }
    final now = DateTime.now().toIso8601String();
    // المالك الحالي (لأغراض الإشعار وحمولة العملية).
    final curRows = await db.query('devices',
        columns: ['id'], where: 'is_owner = 1', limit: 1);
    final curOwner = curRows.isNotEmpty ? '${curRows.first['id']}' : '';
    await db.transaction((txn) async {
      await txn.update('devices', {'is_owner': 0, 'updated_at': now});
      await txn.update(
          'devices',
          {
            'is_owner': 1,
            'user_id': _currentUserId,
            'revoked_at': '',
            'expelled_at': '',
            'is_paired': 1,
            'updated_at': now,
          },
          where: 'id = ?',
          whereArgs: [_deviceId]);
      if (_currentUserId != null) {
        final permStr = defaultPerms(UserRole.admin)
            .entries
            .where((e) => e.value)
            .map((e) => e.key)
            .join(',');
        await txn.update(
            'users',
            {
              'role': 'admin',
              'permissions': permStr,
              'active': 1,
              'is_me': 1,
              'deleted_at': '',
              'updated_at': now,
            },
            where: 'id = ?',
            whereArgs: [_currentUserId]);
      }
      await txn.insert('sync_meta', {'key': 'workspaceMode', 'value': 'host'},
          conflictAlgorithm: ConflictAlgorithm.replace);
      await txn.insert(
          'sync_meta', {'key': 'ownerDeviceId', 'value': _deviceId},
          conflictAlgorithm: ConflictAlgorithm.replace);
    });
    // عملية سيادية فورية لكل الأجهزة: creator_recovery تُقبل لدى الجميع
    // بعد تحقق كلٍّ منها من عقدة creator.json السحابية الدائمة.
    try {
      await queueOperation(
        entityType: EntityKind.setting,
        entityId: 'ownershipTransfer',
        opType: OpKind.settings,
        payload: {
          'key': 'ownershipTransfer',
          'value': jsonEncode({
            'owner_device_id': _deviceId,
            'owner_user_id': _currentUserId,
            'previous_owner_device_id': curOwner,
            'creator_recovery': true,
            'at': now,
          }),
        },
      );
      await setSetting('ownershipEpoch', now);
      await queueOperation(
        entityType: EntityKind.setting,
        entityId: 'ownershipEpoch',
        opType: OpKind.settings,
        payload: {'key': 'ownershipEpoch', 'value': now},
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L10074', e, stackTrace: st);
    }
    // تحديث السحابة فوراً: roster يعكس الملكية الجديدة حالاً.
    try {
      await CloudJoin.pushOwnershipToRoster(
        this,
        backendUrl: url,
        workspaceId: ws,
        newOwnerDeviceId: _deviceId!,
        previousOwnerDeviceId: curOwner.isEmpty ? _deviceId! : curOwner,
      );
    } catch (e, st) {
      // الشبكة غائبة الآن: العملية السيادية في الطابور ستوصل الاسترداد.
      DiagnosticLogger.instance.recordError('repo.c3', e, stackTrace: st);
    }
  }

  /// (صمام أمان — فحص الجاهزية قبل التسليم) يفحص جهاز المستلم ويعيد
  /// قائمة تحذيرات نصية؛ القائمة الفارغة تعني «جاهز». لا يمنع التسليم —
  /// القرار للمدير بعد رؤية التحذيرات.
  Future<List<String>> transferReadinessCheck(String targetDeviceId) async {
    final warnings = <String>[];
    try {
      final db = await _db;
      final rows = await db.query('devices',
          where: 'id = ?', whereArgs: [targetDeviceId], limit: 1);
      if (rows.isEmpty) return ['الجهاز غير موجود في سجل المجموعة.'];
      final d = rows.first;
      if ('${d['revoked_at'] ?? ''}'.isNotEmpty ||
          '${d['expelled_at'] ?? ''}'.isNotEmpty) {
        warnings.add('الجهاز مطرود أو ملغى الاقتران — لا يصلح للاستلام.');
      }
      if ((d['is_paired'] as int? ?? 0) != 1) {
        warnings.add('الجهاز غير مقترن بعد.');
      }
      // آخر ظهور: إن غاب طويلاً فقد يتأخر استلام العملية السيادية.
      final lastSeen = '${d['last_seen_at'] ?? ''}';
      final seen =
          lastSeen.isEmpty ? null : safeParseNullableDateTime(lastSeen);
      if (seen == null) {
        warnings.add('لم يُرصد اتصال حديث لهذا الجهاز — قد يتأخر استلام '
            'الإدارة حتى يفتح التطبيق ويتزامن.');
      } else if (DateTime.now().difference(seen) > const Duration(hours: 1)) {
        warnings.add('آخر اتصال للجهاز منذ أكثر من ساعة — تأكد أنه متصل '
            'بالإنترنت الآن ليستلم الإدارة فوراً.');
      }
      // إصدار أقدم على المستلم = قد لا يدعم آلية النقل السيادية.
      final peerVer = '${d['app_version'] ?? ''}'.trim();
      if (peerVer.isNotEmpty && peerVer != kAppVersion) {
        warnings.add('إصدار التطبيق على الجهاز المستلم ($peerVer) يختلف عن '
            'إصدارك ($kAppVersion) — يُنصح بتحديثه أولاً لضمان انتقال سلس.');
      }
    } catch (e) {
      warnings.add('تعذّر فحص الجهاز: $e');
    }
    return warnings;
  }

  /// (صمام أمان — استرجاع الإدارة) هل يحق لهذا الجهاز استرجاع الملكية؟
  /// نعم إذا: كان هو المدير السابق في آخر تسليم ولم تمض 24 ساعة.
  Future<bool> reclaimOwnershipAvailable() async {
    try {
      if (_deviceId == null) return false;
      if (await isWorkspaceOwner()) return false; // ما زلنا المدير.
      final raw = (await settings())['ownershipHandover'] ?? '';
      if (raw.isEmpty) return false;
      final d = jsonDecode(raw);
      if (d is! Map) return false;
      if ('${d['previous_owner_device_id']}' != _deviceId) return false;
      final at = safeParseNullableDateTime(d['at']);
      if (at == null) return false;
      return DateTime.now().difference(at) < const Duration(hours: 24);
    } catch (_) {
      return false;
    }
  }

  /// (صمام أمان — تنفيذ الاسترجاع) المدير السابق يستعيد الملكية محلياً
  /// ويبث عملية ownershipTransfer سيادية معاكسة لكل الأجهزة — تُستخدم
  /// عندما يتعثر تفعيل الإدارة على الجهاز المستلم (جهاز قديم/معطل).
  Future<void> reclaimOwnership() async {
    _ensureNotVisitMode();
    if (!await reclaimOwnershipAvailable()) {
      throw StateError('استرجاع الإدارة غير متاح: انتهت مهلة الـ 24 ساعة '
          'أو لم تكن المدير السابق.');
    }
    final db = await _db;
    final now = DateTime.now().toIso8601String();
    final raw = (await settings())['ownershipHandover'] ?? '{}';
    final info = jsonDecode(raw) as Map;
    final failedOwner = '${info['new_owner_device_id'] ?? ''}';
    await db.transaction((txn) async {
      await txn.update('devices', {'is_owner': 0, 'updated_at': now});
      await txn.update(
          'devices',
          {
            'is_owner': 1,
            'user_id': _currentUserId,
            'revoked_at': '',
            'expelled_at': '',
            'is_paired': 1,
            'updated_at': now,
          },
          where: 'id = ?',
          whereArgs: [_deviceId]);
      // ترقية مستخدمنا لمدير كامل الصلاحيات مجدداً.
      if (_currentUserId != null) {
        final permStr = defaultPerms(UserRole.admin)
            .entries
            .where((e) => e.value)
            .map((e) => e.key)
            .join(',');
        await txn.update(
            'users',
            {
              'role': 'admin',
              'permissions': permStr,
              'active': 1,
              'is_me': 1,
              'deleted_at': '',
              'updated_at': now,
            },
            where: 'id = ?',
            whereArgs: [_currentUserId]);
      }
      await txn.insert('sync_meta', {'key': 'workspaceMode', 'value': 'host'},
          conflictAlgorithm: ConflictAlgorithm.replace);
      await txn.insert(
          'sync_meta', {'key': 'ownerDeviceId', 'value': _deviceId},
          conflictAlgorithm: ConflictAlgorithm.replace);
      // إبطال بيانات الاسترجاع — تُستخدم مرة واحدة فقط.
      await txn.delete('settings',
          where: 'key = ?', whereArgs: ['ownershipHandover']);
    });
    // بث العملية السيادية المعاكسة + رفع فوري للـ roster السحابي.
    try {
      await queueOperation(
        entityType: EntityKind.setting,
        entityId: 'ownershipTransfer',
        opType: OpKind.settings,
        payload: {
          'key': 'ownershipTransfer',
          'value': jsonEncode({
            'owner_device_id': _deviceId,
            'owner_user_id': _currentUserId,
            'previous_owner_device_id': failedOwner,
            'reclaim': true,
            'at': now,
          }),
        },
      );
      await setSetting('ownershipEpoch', now);
      await queueOperation(
        entityType: EntityKind.setting,
        entityId: 'ownershipEpoch',
        opType: OpKind.settings,
        payload: {'key': 'ownershipEpoch', 'value': now},
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L10230', e, stackTrace: st);
    }
    try {
      final st = await settings();
      final url = effectiveBackendUrl(st['cloudBackendUrl']);
      if (url.isNotEmpty && _deviceId != null) {
        final ws = await activeWorkspaceId();
        await CloudJoin.pushOwnershipToRoster(
          this,
          backendUrl: url,
          workspaceId: ws,
          newOwnerDeviceId: _deviceId!,
          previousOwnerDeviceId: failedOwner,
        );
      }
    } catch (e, st) {
      // الشبكة غائبة: العملية السيادية في الطابور ستوصل الاسترجاع.
      DiagnosticLogger.instance.recordError('repo.c4', e, stackTrace: st);
    }
  }

  /// يُعيد الجهاز إلى الوضع المستقل بعد الطرد من قِبل المدير.
  /// يستدعيها العضو عندما يكتشف أنه مطرود (من استجابة 410 في /ops).
  Future<void> resetToStandaloneAfterExpulsion() =>
      _resetToStandalone(expelled: true);

  // ==================== تهيئة المجموعة من الصفر (المدير فقط) ====================

  /// مفتاح آخر تهيئة كاملة (يمنع تكرارها قبل شهر).
  static const _kLastGroupWipe = 'lastGroupWipeAt';

  /// متى تُتاح التهيئة القادمة؟ null = متاحة الآن.
  Future<DateTime?> groupWipeAvailableAt() async {
    final st = await settings();
    final last = safeParseNullableDateTime(st[_kLastGroupWipe]);
    if (last == null) return null;
    final next = last.add(const Duration(days: 30));
    return DateTime.now().isBefore(next) ? next : null;
  }

  /// «تنظيف وحذف كامل لبيانات التطبيق والأعضاء وتهيئة المجموعة من الصفر»:
  /// - للمدير (owner) فقط، وبعد مصادقة النظام (بصمة/رمز القفل) في الواجهة.
  /// - يحذف كل بيانات الأعمال (حسابات/عمليات/سندات/أصناف/مخزون/دردشة/سلة/
  ///   نشاط/إشعارات) من جهاز المدير، ويبث عمليات حذف متزامنة تُفرغ أجهزة
  ///   الأعضاء كذلك.
  /// - لا يمسّ الإعدادات ولا الصلاحيات ولا المستخدمين ولا الأجهزة المقترنة —
  ///   تبقى المجموعة قائمة ببنيتها وتبدأ بدفاتر فارغة.
  /// - يقفل نفسه شهراً كاملاً بعد التنفيذ.
  Future<void> wipeGroupData() async {
    _ensureNotVisitMode();
    final mode = await workspaceMode();
    if (mode != 'standalone' && !await isWorkspaceOwner()) {
      throw StateError('تهيئة المجموعة متاحة لجهاز المدير فقط.');
    }
    final nextAt = await groupWipeAvailableAt();
    if (nextAt != null) {
      throw StateError(
        'خيار التهيئة مقفل حتى ${nextAt.toIso8601String().substring(0, 10)} '
        '(مرة واحدة كل شهر).',
      );
    }
    final db = await _db;
    final inGroup = mode != 'standalone';
    // 1) بث عمليات حذف للأعضاء + 2) المسح المحلي الكامل لبيانات الأعمال ذرياً داخل db.transaction
    await db.transaction((txn) async {
      if (inGroup) {
        final actorUid = await _effectiveActorUserId(executor: txn);
        final rec = SyncRecorder(
          db: txn,
          deviceId: requireDeviceId,
          workspaceId: requireWorkspaceId,
          userId: actorUid,
        );
        const wipeTables = <(String, EntityKind)>[
          ('transactions', EntityKind.tx),
          ('vouchers', EntityKind.voucher),
          ('stock_moves', EntityKind.stockMove),
          ('items', EntityKind.item),
          ('item_categories', EntityKind.itemCategory),
          ('sections', EntityKind.section),
          ('categories', EntityKind.category),
          ('accounts', EntityKind.account),
        ];
        for (final (table, kind) in wipeTables) {
          final rows = await txn.query(table, columns: ['id']);
          for (final r in rows) {
            await rec.record(
              entityType: kind,
              entityId: '${r['id']}',
              opType: OpKind.delete_,
              payload: {'id': r['id'], '__wipe': 1},
            );
          }
        }
      }
      const tables = [
        'transaction_items',
        'transactions',
        'stock_moves',
        'items',
        'item_categories',
        'sections',
        'categories',
        'vouchers',
        'accounts',
        'messages',
        'conversations',
        'trash',
        'activity',
        'notifications',
      ];
      for (final t in tables) {
        await txn.delete(t);
      }
      await txn.insert('activity', {
        'text': 'تهيئة المجموعة: حذف كامل لبيانات التطبيق والأعضاء',
        'ref_type': 'wipe',
        'ref_id': '',
        'user_name': 'المدير',
        'created_at': DateTime.now().toIso8601String(),
      });
    });
    // 3) قفل الخيار شهراً.
    await setSetting(_kLastGroupWipe, DateTime.now().toIso8601String());
  }

  /// يتحقق العضو مما إذا كان قد طُرِد أو حُظر (بناءً على سجلنا المحلي للأجهزة أو sync_meta).
  Future<bool> amIExpelled() async {
    final mode = await workspaceMode();
    if (mode != 'member') return false;
    try {
      final db = await _db;
      final meta = await db.query(
        'sync_meta',
        where: "key = 'selfRevoked'",
        limit: 1,
      );
      if (meta.isNotEmpty && '${meta.first['value'] ?? ''}'.trim() == '1') {
        return true;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L10368', e, stackTrace: st);
    }
    if (_deviceId == null) return false;
    final me = await ownDeviceRow();
    if (me == null) return false;
    if ((me['is_owner'] ?? 0) == 1) return false;
    final expelled = '${me['expelled_at'] ?? ''}'.trim();
    final revoked = '${me['revoked_at'] ?? ''}'.trim();
    final unpaired = ((me['is_paired'] as int?) ?? 1) == 0;
    return expelled.isNotEmpty || revoked.isNotEmpty || unpaired;
  }

  /// يتحقق من الطرد النهائي فقط (selfRevoked=1 أو expelled_at) المستخدم لإخراج
  /// العضو وإعادته إلى شاشة البداية، بينما يوقف الحظر المؤقت (revoked_at) المزامنة فقط.
  Future<bool> amIPermanentlyExpelled() async {
    final mode = await workspaceMode();
    if (mode != 'member') return false;
    try {
      final db = await _db;
      final meta = await db.query(
        'sync_meta',
        where: "key = 'selfRevoked'",
        limit: 1,
      );
      if (meta.isNotEmpty && '${meta.first['value'] ?? ''}'.trim() == '1') {
        return true;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L10394', e, stackTrace: st);
    }
    if (_deviceId == null) return false;
    final me = await ownDeviceRow();
    if (me == null) return false;
    if ((me['is_owner'] ?? 0) == 1) return false;
    final expelled = '${me['expelled_at'] ?? ''}'.trim();
    return expelled.isNotEmpty;
  }

  // ==================== الدردشة ====================

  /// معرّف ثابت لمحادثة المجموعة — نفسه على كل الأجهزة حتى تتلاقى الرسائل.
  static const int groupConversationId = 777000111;

  /// محادثة المجموعة (بين أجهزة المجموعة فقط) — تُنشأ عند أول استخدام.
  Future<int> groupConversation() async {
    final db = await _db;
    final now = DateTime.now().toIso8601String();
    await db.insert(
        'conversations',
        {
          'id': groupConversationId,
          'workspace_id': requireWorkspaceId,
          'title': 'دردشة المجموعة',
          'created_at': now,
          'updated_at': now,
        },
        conflictAlgorithm: ConflictAlgorithm.ignore);
    return groupConversationId;
  }

  /// يرسل رسالة في دردشة المجموعة ويزامنها فورياً لكل الأجهزة.
  /// متاحة لكل جهاز مقترن حتى بلا صلاحيات — قناة تواصل العضو مع المدير.
  Future<int> sendGroupMessage(String body, {String payload = ''}) async {
    _ensureNotVisitMode();
    final db = await _db;
    await groupConversation();
    final now = DateTime.now().toIso8601String();
    final id = newGlobalId();
    final row = {
      'id': id,
      'conversation_id': groupConversationId,
      'workspace_id': requireWorkspaceId,
      'sender': requireDeviceId, // هوية الجهاز المرسل (تُعرض باسمه)
      'body': body.trim(),
      'kind': 'text',
      'payload': payload,
      'created_at': now,
    };
    // (W-1 ذرّية) الرسالة وعملية مزامنتها في معاملة واحدة — لا رسالة
    // «محلية فقط» إذا فشل تسجيل المزامنة (ولا العكس).
    await db.transaction((txn) async {
      await txn.insert('messages', row);
      await txn.update('conversations', {'updated_at': now},
          where: 'id = ?', whereArgs: [groupConversationId]);
      await queueOperation(
        entityType: EntityKind.message,
        entityId: '$id',
        opType: OpKind.create,
        payload: {...row, 'conv_title': 'دردشة المجموعة'},
        executor: txn,
      );
    });
    return id;
  }

  /// البحث السريع في العمليات والحسابات والأصناف والسندات للإشارة إليها داخل دردشة الفريق.
  Future<List<Map<String, String>>> searchChatReferences(String query) async {
    final db = await _db;
    final q = query.trim();
    final like = '%$q%';
    final out = <Map<String, String>>[];

    try {
      final txRows = await db.rawQuery(
        '''
        SELECT t.id, t.type, t.amount, t.currency, t.description, t.date,
               COALESCE(a.name, '') AS acc_name
        FROM transactions t
        LEFT JOIN accounts a ON a.id = t.account_id
        WHERE COALESCE(t.deleted_at,'') = ''
          AND COALESCE(NULLIF(TRIM(t.workspace_id), ''), ?) = ?
          ${q.isEmpty ? '' : "AND (t.description LIKE ? OR a.name LIKE ? OR CAST(t.id AS TEXT) LIKE ? OR CAST(t.amount AS TEXT) LIKE ?)"}
        ORDER BY t.date DESC, t.id DESC
        LIMIT 8
        ''',
        q.isEmpty
            ? [requireWorkspaceId, requireWorkspaceId]
            : [requireWorkspaceId, requireWorkspaceId, like, like, like, like],
      );
      for (final r in txRows) {
        final opType = OpType.fromCode('${r['type'] ?? ''}');
        final amt = (r['amount'] as num?)?.toDouble() ?? 0.0;
        final cur = '${r['currency'] ?? ''}';
        final acc = '${r['acc_name'] ?? ''}'.trim();
        final desc = '${r['description'] ?? ''}'.trim();
        out.add({
          'ref_type': 'tx',
          'ref_id': '${r['id']}',
          'ref_title': '${opType.label}${acc.isNotEmpty ? ' — $acc' : ''}',
          'ref_subtitle':
              '${Fmt.money(amt, 0)} $cur${desc.isNotEmpty ? ' · $desc' : ''}',
        });
      }

      final accRows = await db.query(
        'accounts',
        columns: ['id', 'name', 'kind', 'phone'],
        where: q.isEmpty
            ? "COALESCE(deleted_at,'') = ''"
            : "COALESCE(deleted_at,'') = '' AND (name LIKE ? OR phone LIKE ?)",
        whereArgs: q.isEmpty ? null : [like, like],
        orderBy: 'updated_at DESC, id DESC',
        limit: 8,
      );
      for (final r in accRows) {
        final kind = AccountKind.fromCode('${r['kind'] ?? 'customer'}');
        final phone = '${r['phone'] ?? ''}'.trim();
        out.add({
          'ref_type': 'account',
          'ref_id': '${r['id']}',
          'ref_title': '${r['name'] ?? ''}',
          'ref_subtitle':
              '${kind.label}${phone.isNotEmpty ? ' · $phone' : ''}',
        });
      }

      final itemRows = await db.query(
        'items',
        columns: ['id', 'name', 'sku', 'quantity', 'sell_price', 'unit'],
        where: q.isEmpty
            ? "COALESCE(is_deleted,0) = 0 AND COALESCE(deleted_at,'') = ''"
            : "COALESCE(is_deleted,0) = 0 AND COALESCE(deleted_at,'') = '' AND (name LIKE ? OR sku LIKE ?)",
        whereArgs: q.isEmpty ? null : [like, like],
        orderBy: 'updated_at DESC, id DESC',
        limit: 8,
      );
      for (final r in itemRows) {
        final qty = (r['quantity'] as num?)?.toDouble() ?? 0.0;
        final price = (r['sell_price'] as num?)?.toDouble() ?? 0.0;
        final unit = '${r['unit'] ?? ''}'.trim();
        out.add({
          'ref_type': 'item',
          'ref_id': '${r['id']}',
          'ref_title': '${r['name'] ?? ''}',
          'ref_subtitle':
              'الرصيد: ${Fmt.qty(qty)}${unit.isNotEmpty ? ' $unit' : ''} · السعر: ${Fmt.money(price, 0)}',
        });
      }

      final vRows = await db.query(
        'vouchers',
        columns: ['id', 'kind', 'amount', 'currency', 'note'],
        where: q.isEmpty
            ? "COALESCE(deleted_at,'') = ''"
            : "COALESCE(deleted_at,'') = '' AND (note LIKE ? OR CAST(id AS TEXT) LIKE ?)",
        whereArgs: q.isEmpty ? null : [like, like],
        orderBy: 'id DESC',
        limit: 6,
      );
      for (final r in vRows) {
        final kind = VoucherKind.fromCode('${r['kind'] ?? 'receipt'}');
        final amt = (r['amount'] as num?)?.toDouble() ?? 0.0;
        final cur = '${r['currency'] ?? ''}';
        final note = '${r['note'] ?? ''}'.trim();
        out.add({
          'ref_type': 'voucher',
          'ref_id': '${r['id']}',
          'ref_title': '${kind.label} #${r['id']}',
          'ref_subtitle':
              '${Fmt.money(amt, 0)} $cur${note.isNotEmpty ? ' · $note' : ''}',
        });
      }
    } catch (e) {
      debugPrint('searchChatReferences error: $e');
    }
    return out;
  }

  /// يرسل مرفقاً (صورة/فيديو/ملف/تسجيل صوتي) في دردشة المجموعة.
  /// الملف يُحفظ محلياً في documents/chat_media ويُضمّن base64 في حمولة
  /// المزامنة ليصل لكل أجهزة المجموعة (حد أقصى 6 MB بعد الترميز).
  /// [kind]: image / video / audio / file — [name]: اسم الملف الأصلي.
  Future<int> sendGroupAttachment({
    required List<int> bytes,
    required String name,
    required String kind,
    String caption = '',
  }) async {
    _ensureNotVisitMode();
    if (bytes.isEmpty) throw StateError('الملف فارغ.');
    // 6 MB خام ≈ 8 MB بعد base64 — حد ناقل LAN.
    if (bytes.length > 6 * 1024 * 1024) {
      throw StateError(
        'حجم الملف يتجاوز الحد المسموح (6 MB) — اختر ملفاً أصغر.',
      );
    }
    final db = await _db;
    await groupConversation();
    final now = DateTime.now().toIso8601String();
    final id = newGlobalId();
    // حفظ محلي: مجلد chat_media داخل documents.
    final dir = await getApplicationDocumentsDirectory();
    final folder = Directory('${dir.path}/chat_media');
    await folder.create(recursive: true);
    final safeName = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    final local = File('${folder.path}/${id}_$safeName');
    await local.writeAsBytes(bytes, flush: true);

    // المسار يُخزَّن نسبياً (chat_media/...) — المطلق يتغيّر بين الأجهزة
    // وبعد تحديثات النظام؛ التحويل للمطلق يحدث وقت العرض فقط.
    await MediaPaths.ensureDocsDir();
    final storedPath = MediaPaths.toRelative(local.path);
    final meta = jsonEncode({
      'name': name,
      'size': bytes.length,
      'path': storedPath,
    });
    final row = {
      'id': id,
      'conversation_id': groupConversationId,
      'workspace_id': requireWorkspaceId,
      'sender': requireDeviceId,
      'body': caption.trim(),
      'kind': kind,
      'payload': meta,
      'created_at': now,
    };
    // (W-1 ذرّية) المرفق وعملية مزامنته في معاملة واحدة مع تضمين file_b64 لمزامنة المرفق بين الأجهزة.
    final b64Payload = base64Encode(bytes);
    await db.transaction((txn) async {
      await txn.insert('messages', row);
      await txn.update('conversations', {'updated_at': now},
          where: 'id = ?', whereArgs: [groupConversationId]);
      await queueOperation(
        entityType: EntityKind.message,
        entityId: '$id',
        opType: OpKind.create,
        payload: {
          ...row,
          'conv_title': 'دردشة المجموعة',
          'file_name': name,
          'file_b64': b64Payload,
        },
        executor: txn,
      );
    });
    return id;
  }

  /// يرسل مرفقاً (صورة/فيديو/ملف/تسجيل صوتي) في محادثة 1:1 مع حساب.
  /// المحادثات الفردية محلية فقط (خارج نطاق المزامنة) — لذلك يُحفظ الملف
  /// محلياً في documents/chat_media دون أي عملية مزامنة.
  Future<int> sendConversationAttachment({
    required int conversationId,
    required List<int> bytes,
    required String name,
    required String kind,
    String caption = '',
  }) async {
    _ensureNotVisitMode();
    if (bytes.isEmpty) throw StateError('الملف فارغ.');
    final db = await _db;
    final now = DateTime.now().toIso8601String();
    // حفظ محلي: مجلد chat_media داخل documents (نفس مجلد دردشة المجموعة).
    final dir = await getApplicationDocumentsDirectory();
    final folder = Directory('${dir.path}/chat_media');
    await folder.create(recursive: true);
    final safeName = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    final local = File(
        '${folder.path}/c${conversationId}_${DateTime.now().millisecondsSinceEpoch}_$safeName');
    await local.writeAsBytes(bytes, flush: true);

    await MediaPaths.ensureDocsDir();
    final meta = jsonEncode({
      'name': name,
      'size': bytes.length,
      'path': MediaPaths.toRelative(local.path),
    });
    final id = await db.insert('messages', {
      'conversation_id': conversationId,
      'workspace_id': requireWorkspaceId,
      'sender': 'me',
      'body': caption.trim(),
      'kind': kind,
      'payload': meta,
      'created_at': now,
    });
    await db.update('conversations', {'updated_at': now},
        where: 'id = ?', whereArgs: [conversationId]);
    return id;
  }

  /// رسائل دردشة المجموعة (الأقدم أولاً).
  Future<List<ChatMessage>> groupMessages({int limit = 300}) async {
    final db = await _db;
    final rows = await db.query(
      'messages',
      where: "conversation_id = ? AND COALESCE(deleted_at,'') = ''",
      whereArgs: [groupConversationId],
      orderBy: 'created_at ASC, id ASC',
      limit: limit,
    );
    return rows.map(ChatMessage.fromMap).toList();
  }

  /// محادثة فردية مع عضو مجموعة (جهاز مقترن) — تُنشأ عند أول فتح.
  /// المحادثات الفردية محصورة بأعضاء المجموعة فقط (لا عملاء خارجيين)،
  /// مفتاح التمييز معرف الجهاز peer:<deviceId> ثابت حتى لو تغيّر الاسم.
  Future<int> conversationForPeer(String deviceId, String name) async {
    final db = await _db;
    final key = 'peer:$deviceId';
    final r = await db.query(
      'conversations',
      where: 'title = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (r.isNotEmpty) return r.first['id'] as int;
    final now = DateTime.now().toIso8601String();
    return db.insert('conversations', {
      'title': key,
      'created_at': now,
      'updated_at': now,
    });
  }

  /// محادثة لكل حساب، تُنشأ عند أول رسالة.
  Future<int> conversationFor(Account a) async {
    final db = await _db;
    final r = await db.query(
      'conversations',
      where: 'title = ?',
      whereArgs: [a.name],
    );
    if (r.isNotEmpty) return r.first['id'] as int;
    final now = DateTime.now().toIso8601String();
    return db.insert('conversations', {
      'title': a.name,
      'created_at': now,
      'updated_at': now,
    });
  }

  Future<List<Map<String, Object?>>> conversations() async {
    final db = await _db;
    // (دفعة 57) المحذوف ناعماً لا يظهر.
    return db.query('conversations',
        where: "COALESCE(deleted_at,'') = ''", orderBy: 'updated_at DESC');
  }

  Future<List<ChatMessage>> messages(int conversationId) async {
    final db = await _db;
    final rows = await db.query(
      'messages',
      where: "conversation_id = ? AND COALESCE(deleted_at,'') = ''",
      whereArgs: [conversationId],
      orderBy: 'id ASC',
    );
    return rows.map(ChatMessage.fromMap).toList();
  }

  Future<int> sendMessage(ChatMessage m) async {
    _ensureNotVisitMode();
    final db = await _db;
    final id = await db.insert('messages', m.toMap());
    await db.update(
      'conversations',
      {'updated_at': DateTime.now().toIso8601String()},
      where: 'id = ?',
      whereArgs: [m.conversationId],
    );
    return id;
  }

  /// (دفعة 57) حذف ناعم متماثل: الرسالة تُوسم deleted_at/deleted_by ولا
  /// تُمحى فيزيائياً — عملية delete_message تُقيَّد في سجل العمليات وتنتشر
  /// لكل الأجهزة (apply_remote يسوّم deleted_at تلقائياً عند وجود العمود).
  Future<void> deleteMessage(int id) async {
    _ensureNotVisitMode();
    final db = await _db;
    final now = DateTime.now().toIso8601String();
    final rows =
        await db.query('messages', where: 'id = ?', whereArgs: [id], limit: 1);
    if (rows.isEmpty) return;
    // (W-1 ذرّية) التوسيم وعملية الحذف المتزامنة في معاملة واحدة.
    await db.transaction((txn) async {
      await txn.update(
        'messages',
        {
          'deleted_at': now,
          'deleted_by': requireDeviceId,
          'sync_state': 'pending',
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      await queueOperation(
        entityType: EntityKind.message,
        entityId: '$id',
        opType: OpKind.delete_,
        payload: {
          ...rows.first,
          'deleted_at': now,
          'deleted_by': requireDeviceId,
        },
        executor: txn,
      );
    });
  }

  /// (دفعة 57) حذف ناعم لمحادثة كاملة: توسم المحادثة وكل رسائلها
  /// deleted_at/deleted_by في معاملة واحدة، وتُبث عملية delete_conversation
  /// متماثلة للأقران (كلٌّ منهم يسوّم نسخته المحلية بنفس الطريقة).
  Future<void> deleteConversation(int id) async {
    _ensureNotVisitMode();
    final db = await _db;
    final now = DateTime.now().toIso8601String();
    final rows = await db.query('conversations',
        where: 'id = ?', whereArgs: [id], limit: 1);
    if (rows.isEmpty) return;
    await db.transaction((txn) async {
      await txn.update(
        'conversations',
        {
          'deleted_at': now,
          'deleted_by': requireDeviceId,
          'sync_state': 'pending',
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      await txn.update(
        'messages',
        {
          'deleted_at': now,
          'deleted_by': requireDeviceId,
          'sync_state': 'pending',
        },
        where: "conversation_id = ? AND COALESCE(deleted_at,'') = ''",
        whereArgs: [id],
      );
    });
    await queueOperation(
      entityType: EntityKind.conversation,
      entityId: '$id',
      opType: OpKind.delete_,
      payload: {
        ...rows.first,
        'deleted_at': now,
        'deleted_by': requireDeviceId,
      },
    );
  }

  /// (دفعة 58 — متطلب 4) التنظيف التلقائي للدردشة: كل رسالة (مجموعة أو
  /// فردية) أقدم من 24 ساعة تُحذف نهائياً من هذا الجهاز مع ملف مرفقها من
  /// documents/chat_media. تعمل دورياً عند الإقلاع وفي دورة الصيانة —
  /// على كل جهاز محلياً، والمدير يطهّر المسار السحابي بالتوازي
  /// (CloudJoin.purgeOldChatOperations). يعيد عدد الرسائل المحذوفة.
  /// (متطلب 10 — نظام الحذف التلقائي الدوري لرسائل المجموعات Auto-Purge & Retention Policy)
  /// يحذف تلقائياً وبشكل نهائي كافة الرسائل التي تجاوزت فترة البقاء المحددة (3، 7، 30 يوماً).
  Future<int> purgeOldChatMessages({int? retentionDays}) async {
    int days = retentionDays ?? 7;
    try {
      final st = await settings();
      final custom = int.tryParse(st['chat.retention_days'] ?? '');
      if (custom != null && custom > 0) days = custom;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L10860', e, stackTrace: st);
    }
    return purgeExpiredChatMessages(ttl: Duration(days: days));
  }

  /// (2026-09-24) تنظيف سجل [operations] في نمط الحساب الفردي.
  ///
  /// في النمط الفردي لا يوجد ناقل سحابي (ولا صفوف sync_queue أصلاً)، فتبقى
  /// كل عملية محلية مكدَّسة إلى الأبد ويتضخّم حجم القاعدة بلا داعٍ. نحذف
  /// العمليات الأقدم من مهلة الاحتفاظ بشرطين:
  ///   • ليست معلّقة في sync_queue (لم تُسلَّم بعد).
  ///   • ليست أحدث عملية لكيانها (آخر حالة لكل كيان تُحفظ دائماً).
  /// تُستدعى من دورة الصيانة (كل 6 ساعات) وعند الإقلاع. تعيد عدد المحذوف.
  Future<int> pruneIndividualOperations({
    Duration retention = const Duration(days: 90),
  }) async {
    final db = await _db;
    final st = await db.query('settings',
        columns: ['key', 'value'],
        where: 'key IN (?, ?)',
        whereArgs: ['account.type', 'cloudBackendUrl']);
    final map = {for (final r in st) r['key'] as String: r['value'] as String?};
    final individual = isLocalStandaloneAccountType(map['account.type']);
    // احتياط: بلا ناقل سحابي مهيأ ⇒ لا مستهلك للسجل، والتنظيف آمن أيضاً.
    final noTransport = effectiveBackendUrl(map['cloudBackendUrl']).isEmpty;
    if (!individual && !noTransport) return 0;
    final cutoff = DateTime.now().subtract(retention).toIso8601String();
    try {
      return await db.rawDelete('''
        DELETE FROM operations
        WHERE timestamp < ?
          AND id NOT IN (
            SELECT operation_id FROM sync_queue
            WHERE status IN ('pending', 'syncing')
          )
          AND id NOT IN (
            SELECT o2.id FROM operations o2
            WHERE o2.entity_type = operations.entity_type
              AND o2.entity_id = operations.entity_id
              AND o2.rowid = (
                SELECT o3.rowid FROM operations o3
                WHERE o3.entity_type = operations.entity_type
                  AND o3.entity_id = operations.entity_id
                ORDER BY o3.timestamp DESC, o3.rowid DESC
                LIMIT 1
              )
          )
      ''', [cutoff]);
    } catch (_) {
      return 0;
    }
  }

  Future<int> purgeExpiredChatMessages({Duration? ttl}) async {
    final db = await _db;
    Duration effectiveTtl = ttl ?? const Duration(hours: 24);
    if (ttl == null) {
      try {
        final st = await settings();
        final days = int.tryParse(st['chat.retention_days'] ?? '');
        if (days != null && days > 0) effectiveTtl = Duration(days: days);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L10920', e, stackTrace: st);
      }
    }
    final cutoff = DateTime.now().subtract(effectiveTtl).toIso8601String();
    List<Map<String, Object?>> old;
    try {
      old = await db.query('messages',
          columns: ['id', 'kind', 'payload'],
          where: 'created_at < ?',
          whereArgs: [cutoff]);
    } catch (_) {
      old = const [];
    }
    // 1) ملفات المرفقات على القرص (المسار النسبي داخل payload).
    for (final m in old) {
      final kind = '${m['kind'] ?? ''}';
      if (!const {'image', 'video', 'audio', 'file'}.contains(kind)) continue;
      var path = '${m['payload'] ?? ''}'.trim();
      if (path.isEmpty) continue;
      // الحمولة قد تكون JSON فيها path — أو المسار مباشرة.
      if (path.startsWith('{')) {
        try {
          final d = jsonDecode(path);
          if (d is Map) path = '${d['path'] ?? ''}'.trim();
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L10943', e, stackTrace: st);
        }
      }
      if (path.isEmpty) continue;
      try {
        final f = File(MediaPaths.toAbsolute(path));
        if (f.existsSync()) f.deleteSync();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L10949', e, stackTrace: st);
      }
    }
    // 2) صفوف الرسائل نفسها (حذف صلب — انتهى عمرها المقرر).
    var n = 0;
    if (old.isNotEmpty) {
      n = await db
          .delete('messages', where: 'created_at < ?', whereArgs: [cutoff]);
    }
    // 3) عمليات message المحلية المرفوعة (synced) الأقدم من المهلة —
    //    حمولاتها قد تتضمن base64 ضخماً ولا فائدة من بقائها.
    try {
      await db.rawDelete('''
        DELETE FROM operations
        WHERE entity_type = 'message' AND synced = 1 AND timestamp < ?
          AND NOT EXISTS (
            SELECT 1 FROM sync_queue q
            WHERE q.operation_id = operations.id
              AND q.status IN ('pending', 'syncing')
          )
      ''', [cutoff]);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L10969', e, stackTrace: st);
    }
    return n;
  }

  // ==================== التصنيفات ====================

  Future<List<String>> categories() async {
    final db = await _db;
    final rows = await db.query('categories', orderBy: 'name ASC');
    return rows.map((r) => r['name'] as String).toList();
  }

  Future<void> addCategory(String name) async {
    _ensureNotVisitMode();
    final db = await _db;
    final row = {
      'id': newGlobalId(),
      'workspace_id': requireWorkspaceId,
      'name': name,
      'scope': 'account',
      'created_at': DateTime.now().toIso8601String(),
    };
    // (W-1 ذرّية) الإدراج وعملية المزامنة في معاملة واحدة.
    await db.transaction((txn) async {
      await txn.insert('categories', row);
      // مزامنة التصنيف لكل الأجهزة مثل أي كيان آخر.
      await queueOperation(
        entityType: EntityKind.category,
        entityId: '${row['id']}',
        opType: OpKind.create,
        payload: row,
        executor: txn,
      );
    });
  }

  Future<void> deleteCategory(String name) async {
    _ensureNotVisitMode();
    final db = await _db;
    final rows = await db.query('categories',
        columns: ['id'], where: 'name = ?', whereArgs: [name]);
    // (W-1 ذرّية) الحذف وعمليات المزامنة الناتجة في معاملة واحدة.
    await db.transaction((txn) async {
      await txn.delete('categories', where: 'name = ?', whereArgs: [name]);
      for (final r in rows) {
        await queueOperation(
          entityType: EntityKind.category,
          entityId: '${r['id']}',
          opType: OpKind.delete_,
          payload: {'id': r['id'], 'name': name},
          executor: txn,
        );
      }
    });
  }

  // ==================== سلة المهملات ====================

  Future<List<Map<String, Object?>>> trash() async {
    final db = await _db;
    // ندمج سلة المحذوفات القديمة مع العناصر المحذوفة ناعمًا حتى ننقل بالكامل.
    final legacy = await db.query('trash', orderBy: 'id DESC');
    return legacy;
  }

  /// الأعمدة التي تُحيل إلى حساب مالي (الأب المرجعي) في الجداول المختلفة.
  static const _parentAccountColumns = <String>[
    'account_id',
    'from_id',
    'to_id'
  ];

  /// (سلامة السلة) يتحقق أن كل حساب يُحال إليه في [row] ما زال موجوداً في
  /// جدول `accounts` قبل إعادة إدخال الصف.
  ///
  /// يمنع استرجاع سجل فقد أباه: فالقيود الأجنبية مفعّلة
  /// (`PRAGMA foreign_keys = ON`)، وأي إدخال بمعرّف حساب معدوم كان يرفعه
  /// SQLite باستثناء غير معالَج يظهر كانهيار أحمر في الواجهة.
  Future<void> _ensureParentAccounts(
    DatabaseExecutor ex,
    Map<String, Object?> row,
  ) async {
    for (final col in _parentAccountColumns) {
      if (!row.containsKey(col)) continue;
      final v = row[col];
      if (v == null) continue;
      final id = v is int ? v : int.tryParse('$v');
      if (id == null || id <= 0) {
        row[col] = null;
        continue;
      }
      final found = await ex.query(
        'accounts',
        columns: const ['id'],
        where: "id = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [id],
        limit: 1,
      );
      if (found.isEmpty) throw ParentAccountNotFoundException(id, col);
      row[col] = id;
    }
  }

  /// يتحقق من المراجع الأجنبية الاختيارية (مثل category_id، section_id، item_id، parent_id)
  /// ويصفرها إلى `null` إن كان السجل الأب محذوفاً نهائياً لمنع فشل `PRAGMA foreign_keys = ON`.
  Future<void> _sanitizeOptionalForeignKeys(
    DatabaseExecutor ex,
    String store,
    Map<String, Object?> row,
  ) async {
    Future<void> checkOptionalFk(String col, String parentTable) async {
      if (!row.containsKey(col)) return;
      final v = row[col];
      if (v == null) return;
      final id = v is int ? v : int.tryParse('$v');
      if (id == null || id <= 0) {
        row[col] = null;
        return;
      }
      final found = await ex.query(
        parentTable,
        columns: const ['id'],
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );
      row[col] = found.isEmpty ? null : id;
    }

    if (store == 'transaction_items') {
      await checkOptionalFk('item_id', 'items');
    } else if (store == 'items') {
      await checkOptionalFk('category_id', 'item_categories');
      await checkOptionalFk('section_id', 'inventory_sections');
    } else if (store == 'item_categories') {
      await checkOptionalFk('parent_id', 'item_categories');
      await checkOptionalFk('section_id', 'inventory_sections');
    } else if (store == 'stock_moves') {
      final v = row['item_id'];
      final id = v is int ? v : int.tryParse('$v');
      if (id == null || id <= 0) {
        throw StateError('لا يمكن استرجاع حركة مخزون بدون صنف صالح.');
      }
      final found = await ex.query(
        'items',
        columns: const ['id'],
        where: "id = ? AND COALESCE(deleted_at, '') = '' AND COALESCE(is_deleted, 0) = 0",
        whereArgs: [id],
        limit: 1,
      );
      if (found.isEmpty) {
        throw StateError(
          'لا يمكن استرجاع حركة المخزون لأن الصنف المرتبط بها (#$id) محذوف أو غير موجود.',
        );
      }
      row['item_id'] = id;
    }
  }

  /// يفكّ حمولة سلة إلى خريطة صفٍّ واحد (حمولة العمليات مغلّفة بـ transaction).
  Map<String, Object?>? _trashRowOf(Object? decoded) {
    if (decoded is! Map) return null;
    if (decoded['transaction'] is Map) {
      return Map<String, Object?>.from(decoded['transaction'] as Map);
    }
    return Map<String, Object?>.from(decoded);
  }

  Future<bool> _prepareItemForStockMoveRestoreInTxn(
    Transaction txn,
    SyncRecorder rec, {
    required int? itemId,
    required String itemName,
    required int txId,
    required String now,
    Set<int>? warnedMissingItemIds,
  }) async {
    if (itemId == null || itemId <= 0) return false;
    final rows = await txn.query(
      'items',
      where: 'id = ?',
      whereArgs: [itemId],
      limit: 1,
    );
    if (rows.isEmpty) {
      if (warnedMissingItemIds == null || warnedMissingItemIds.add(itemId)) {
        final label = itemName.trim().isNotEmpty ? itemName.trim() : '#$itemId';
        debugPrint(
          'restoreFromTrash: skipped orphan stock move for hard-deleted item $itemId ($label) on tx $txId',
        );
        await logActivityTx(
          txn,
          'تحذير استعادة الفاتورة #$txId: تم تخطي حركة مخزون الصنف «$label» (#$itemId) لأنه محذوف نهائياً من النظام.',
          'stock',
          '$txId',
        );
      }
      return false;
    }
    final row = rows.first;
    final isHidden = ((row['archived'] as num?)?.toInt() ?? 0) != 0 ||
        ((row['is_deleted'] as num?)?.toInt() ?? 0) != 0 ||
        ((row['is_active'] as num?)?.toInt() ?? 1) != 1 ||
        '${row['deleted_at'] ?? ''}'.trim().isNotEmpty;
    if (isHidden) {
      await txn.update(
        'items',
        {
          'archived': 0,
          'is_deleted': 0,
          'is_active': 1,
          'deleted_at': '',
          'restore_op_id': '',
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: [itemId],
      );
      final restoredRows = await txn.query(
        'items',
        where: 'id = ?',
        whereArgs: [itemId],
        limit: 1,
      );
      if (restoredRows.isNotEmpty) {
        await rec.record(
          entityType: EntityKind.item,
          entityId: '$itemId',
          opType: OpKind.restore,
          payload: Map<String, Object?>.from(restoredRows.first),
        );
      }
    }
    return true;
  }

  /// يعيد سجلًا محذوفًا إلى جدوله الأصلي.
  /// يدعم السجلات القديمة (hard delete مع payload محفوظ) والسجلات الجديدة التي تحمل entity_id.
  /// [R3-C06 / Phase 2] دالة موحّدة لإعادة احتساب متوسط التكلفة المرجح (WAC) للأصناف المتأثرة
  /// باستخدام طبقة التقييم المنفصلة [WacState] وطيّ حركات الدفتر باستبعاد القيود المعكوسة (`reverses_move_id`).
  Future<void> _recalculateWacForItemsInTxn(
    DatabaseExecutor txn,
    SyncRecorder rec,
    Iterable<int> itemIds, {
    required String now,
  }) async {
    final ids = itemIds.where((id) => id > 0).toSet();
    if (ids.isEmpty) return;
    final curRates = await _loadCurrencyRatesInEx(txn);
    final curDecs = <String, int>{
      for (final c in kDefaultCurrencies)
        c.code.trim().toUpperCase(): c.decimal,
    };
    try {
      final curRows = await txn.query(
        'currencies',
        columns: const ['code', 'decimal'],
        where: 'workspace_id = ?',
        whereArgs: [requireWorkspaceId],
      );
      for (final cr in curRows) {
        final cCode = '${cr['code'] ?? ''}'.trim().toUpperCase();
        final dVal = (cr['decimal'] as num?)?.toInt();
        if (cCode.isNotEmpty && dVal != null) curDecs[cCode] = dVal;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L11234', e, stackTrace: st);
    }

    final purTagRe = RegExp(r'\[#pur:(\d+)\]');
    final pretTagRe = RegExp(r'\[#pret:(\d+)\]');

    Future<double> convertMovePrice({
      required double price,
      required String notes,
      required String itemCur,
      required bool isReturn,
    }) async {
      if (price <= 0 || itemCur.isEmpty) return price;
      final m = (isReturn ? pretTagRe : purTagRe).firstMatch(notes);
      if (m == null) return price;
      final txId = int.tryParse(m.group(1) ?? '');
      if (txId == null) return price;
      final ptRows = await txn.query(
        'transactions',
        columns: const ['currency', 'rate', 'type'],
        where: 'id = ?',
        whereArgs: [txId],
        limit: 1,
      );
      if (ptRows.isEmpty) return price;
      final pCur = '${ptRows.first['currency'] ?? ''}'.trim().toUpperCase();
      if (pCur.isEmpty || pCur == itemCur) return price;
      final rawRate = ((ptRows.first['rate'] as num?) ?? 0).toDouble();
      final txType = '${ptRows.first['type'] ?? ''}'.trim();
      final rateOverride =
          (txType != OpType.transfer.code && rawRate.isFinite && rawRate > 0)
              ? rawRate
              : null;
      return CurrencyMath.convertWithBaseRate(
        price,
        fromCurrency: pCur,
        toCurrency: itemCur,
        baseRates: curRates,
        fromBaseRateOverride: rateOverride,
      );
    }

    for (final itemId in ids) {
      final itemRows = await txn.query(
        'items',
        where: 'id = ?',
        whereArgs: [itemId],
        limit: 1,
      );
      if (itemRows.isEmpty) continue;
      final itemCur =
          '${itemRows.first['currency'] ?? ''}'.trim().toUpperCase();
      final currentBuyPrice =
          ((itemRows.first['buy_price'] as num?) ?? 0).toDouble();
      final itemDec = curDecs[itemCur] ?? 2;
      final moves = await txn.query(
        'stock_moves',
        where: "item_id = ? AND COALESCE(deleted_at, '') = ''",
        whereArgs: [itemId],
        orderBy: 'date ASC, created_at ASC, id ASC',
      );
      if (moves.isEmpty) continue;

      double? fallbackWacFromCreateOp;
      try {
        final createOpRows = await txn.query(
          'operations',
          columns: const ['payload'],
          where:
              "entity_type = 'item' AND entity_id = ? AND op_type = 'create'",
          whereArgs: ['$itemId'],
          orderBy: 'version ASC, timestamp ASC',
          limit: 1,
        );
        if (createOpRows.isNotEmpty) {
          final decPayload = jsonDecode('${createOpRows.first['payload'] ?? ''}');
          if (decPayload is Map && decPayload['buy_price'] is num) {
            final bp = (decPayload['buy_price'] as num).toDouble();
            if (bp.isFinite && bp > 0) fallbackWacFromCreateOp = bp;
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L11314', e, stackTrace: st);
      }

      final records = moves.map(StockLedgerMoveRecord.fromMap).toList();
      final convertedUnitCostById = <int, double>{};
      for (var i = 0; i < records.length; i++) {
        final recMove = records[i];
        if (recMove.kind == StockKind.opening) {
          final c = recMove.unitCost > 0 ? recMove.unitCost : recMove.unitPrice;
          if (c > 0) convertedUnitCostById[recMove.id ?? -(i + 1)] = c;
          continue;
        }
        if (recMove.kind != StockKind.purchase &&
            recMove.kind != StockKind.purchaseReturn) {
          continue;
        }
        var p = recMove.unitPrice > 0 ? recMove.unitPrice : recMove.unitCost;
        if (p.isFinite && p > 0) {
          p = await convertMovePrice(
            price: p,
            notes: recMove.notes,
            itemCur: itemCur,
            isReturn: recMove.kind == StockKind.purchaseReturn,
          );
          convertedUnitCostById[recMove.id ?? -(i + 1)] = p;
        }
      }

      final recalcState = WacState.recomputeFromMoves(
        records,
        fallbackWac: fallbackWacFromCreateOp ?? currentBuyPrice,
        currencyDecimals: itemDec,
        unitPriceConverter: (mv) {
          if (mv.id != null && convertedUnitCostById.containsKey(mv.id)) {
            return convertedUnitCostById[mv.id!]!;
          }
          return mv.kind == StockKind.opening
              ? (mv.unitCost > 0 ? mv.unitCost : mv.unitPrice)
              : (mv.unitPrice > 0 ? mv.unitPrice : mv.unitCost);
        },
      );

      final lastActiveMoveId = records.isNotEmpty ? records.last.id : null;
      await StockLedgerStore.saveItemValuation(
        txn,
        workspaceId: requireWorkspaceId,
        itemId: itemId,
        currency: itemCur.isEmpty ? 'YER' : itemCur,
        state: recalcState,
        lastMoveId: lastActiveMoveId,
        nowIso: now,
      );

      if (recalcState.wacCost >= 0 &&
          recalcState.wacCost.isFinite &&
          (recalcState.wacCost > 0 || fallbackWacFromCreateOp != null) &&
          (recalcState.wacCost - currentBuyPrice).abs() > 1e-9) {
        await txn.update(
          'items',
          {'buy_price': recalcState.wacCost, 'updated_at': now},
          where: 'id = ?',
          whereArgs: [itemId],
        );
        final updatedItemRows = await txn.query(
          'items',
          where: 'id = ?',
          whereArgs: [itemId],
          limit: 1,
        );
        if (updatedItemRows.isNotEmpty) {
          await rec.record(
            entityType: EntityKind.item,
            entityId: '$itemId',
            opType: OpKind.update,
            payload: Map<String, Object?>.from(updatedItemRows.first)
              ..['id'] = itemId
              ..['__qty_changed'] = 0,
          );
        }
      }
    }
  }

  /// [R3-C01] إدراج/تحديث صريح بدون INSERT OR REPLACE لتجنب تفعيل ON DELETE CASCADE.
  Future<void> _upsertRowByIdNoReplace(
    DatabaseExecutor txn,
    String table,
    Map<String, Object?> row,
  ) async {
    final pkCol = table == 'currencies' ? 'code' : 'id';
    final pkVal = row[pkCol];
    List<Map<String, Object?>> existing = const [];
    if (pkVal != null) {
      if (table == 'currencies' && row['workspace_id'] != null) {
        existing = await txn.query(
          table,
          columns: [pkCol],
          where: 'code = ? AND workspace_id = ?',
          whereArgs: [pkVal, row['workspace_id']],
          limit: 1,
        );
      } else {
        existing = await txn.query(
          table,
          columns: [pkCol],
          where: '$pkCol = ?',
          whereArgs: [pkVal],
          limit: 1,
        );
      }
    }
    if (existing.isEmpty && table == 'warehouse_stocks') {
      final wsId = row['workspace_id'];
      final whId = row['warehouse_id'];
      final itId = row['item_id'];
      if (wsId != null && whId != null && itId != null) {
        existing = await txn.query(
          table,
          columns: [pkCol],
          where: 'workspace_id = ? AND warehouse_id = ? AND item_id = ?',
          whereArgs: [wsId, whId, itId],
          limit: 1,
        );
      }
    }
    if (existing.isNotEmpty) {
      final targetPk = existing.first[pkCol];
      final updateMap = Map<String, Object?>.from(row)..remove(pkCol);
      if (table == 'currencies' && row['workspace_id'] != null) {
        await txn.update(
          table,
          updateMap,
          where: 'code = ? AND workspace_id = ?',
          whereArgs: [targetPk, row['workspace_id']],
        );
      } else {
        await txn.update(
          table,
          updateMap,
          where: '$pkCol = ?',
          whereArgs: [targetPk],
        );
      }
    } else {
      await txn.insert(table, row);
    }
  }

  /// يعيد أحدث معرّف سجل في سلة المهملات لمتجر محدد (لإتاحة زر «تراجع» الآمن بعد الحذف).
  Future<int?> latestTrashIdForStore(String store) async {
    final db = await _db;
    final rows = await db.query(
      'trash',
      columns: const ['id'],
      where: 'store = ?',
      whereArgs: [store],
      orderBy: 'id DESC',
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final raw = rows.first['id'];
    return raw is int ? raw : int.tryParse('$raw');
  }

  Future<void> restoreFromTrash(int trashId) async {
    await _ensureCan('add_tx'); // الاسترجاع = إعادة إنشاء السجل.
    final db = await _db;
    final r = await db.query('trash', where: 'id = ?', whereArgs: [trashId]);
    if (r.isEmpty) return;
    final store = r.first['store'] as String;
    final now = DateTime.now().toIso8601String();
    Object? decoded;
    try {
      decoded = jsonDecode(r.first['payload'] as String);
    } catch (_) {
      decoded = null;
    }
    if (store == 'transactions' || store == 'vouchers') {
      final rowMap = _trashRowOf(decoded);
      if (rowMap != null) {
        await _ensureNotAuditLockedDate(
          safeParseNullableDateTime(rowMap['date']),
        );
      }
    }
    await db.transaction((txn) async {
      final rec = SyncRecorder(
        db: txn,
        deviceId: requireDeviceId,
        workspaceId: requireWorkspaceId,
        userId: await _effectiveActorUserId(executor: txn),
      );
      if (store == 'transactions' &&
          decoded is Map &&
          decoded['transaction'] is Map) {
        final decodedMap = Map<String, Object?>.from(decoded);
        final tx = Map<String, Object?>.from(decodedMap['transaction'] as Map);
        // وسوم المزامنة الداخلية (مثل __sync_entity) ليست أعمدة حقيقية.
        tx.removeWhere((k, _) => k.startsWith('__'));
        // (سلامة السلة) لا استرجاع قبل التأكد من وجود الحساب الأب ونشاطه.
        await _ensureParentAccounts(txn, tx);
        tx['deleted_at'] = '';
        tx['deleted_by'] = null;
        tx['restore_op_id'] = '';
        tx['updated_at'] = now;
        await _upsertRowByIdNoReplace(txn, 'transactions', tx);
        final txIdRaw = tx['id'];
        final txId = txIdRaw is int ? txIdRaw : int.tryParse('$txIdRaw');
        if (txId != null) {
          // استعادة أسطر وأصناف الفاتورة كاملة من حمولة المهملات مع حفظ معرف الصنف
          // الأصلي قبل تعقيم المفاتيح الأجنبية لرصد الأصناف المحذوفة نهائياً.
          final rawItems = decodedMap['items'];
          final restoredEntries = <({InvoiceLine line, int? originalItemId})>[];
          if (rawItems is List && rawItems.isNotEmpty) {
            await txn.delete(
              'transaction_items',
              where: 'tx_id = ?',
              whereArgs: [txId],
            );
            for (final raw in rawItems) {
              if (raw is Map) {
                final lm = Map<String, Object?>.from(raw);
                lm.removeWhere((k, _) => k.startsWith('__'));
                final rawItemId = lm['item_id'];
                final origItemId =
                    rawItemId is int ? rawItemId : int.tryParse('$rawItemId');
                lm['tx_id'] = txId;
                lm['workspace_id'] = requireWorkspaceId;
                lm['id'] ??= newGlobalId();
                await _sanitizeOptionalForeignKeys(txn, 'transaction_items', lm);
                await _upsertRowByIdNoReplace(txn, 'transaction_items', lm);
                restoredEntries.add((
                  line: InvoiceLine.fromMap(lm),
                  originalItemId: origItemId,
                ));
              }
            }
          } else {
            final existingRows = await _lineMaps(txn, txId);
            for (final row in existingRows) {
              final line = InvoiceLine.fromMap(row);
              restoredEntries.add((line: line, originalItemId: line.itemId));
            }
          }

          // إعادة عكس/ترحيل حركات المخزون ذرياً حسب نوع الفاتورة
          // [C2] استعادة الفواتير إلى نفس مخزن الفاتورة الأصلي (أو المخزن الرئيسي الموحّد للمنشأة)
          final origWhId = (tx['warehouse_id'] as num?)?.toInt() ??
              await _resolveCanonicalMainWarehouseIdInTxn(txn);
          final txType = OpType.fromCode('${tx['type'] ?? 'debit'}');
          final docKind = '${tx['doc_kind'] ?? ''}'.trim();
          final txNotesStr = '${tx['notes'] ?? ''}';
          final isSaleType = docKind != 'purchase' &&
              docKind != 'purchase_return' &&
              docKind != 'sale_return' &&
              (txType == OpType.revenue ||
                  txType == OpType.debit ||
                  txType == OpType.inflow);
          final warnedMissingItemIds = <int>{};
          if (isSaleType &&
              restoredEntries.isNotEmpty &&
              !txNotesStr.contains('[NO_STOCK_DEDUCT]')) {
            final nowDt = DateTime.now();
            final origTxDt = safeParseNullableDateTime(tx['date']) ?? nowDt;
            final refLabel = '${tx['reference'] ?? ''}'.trim();
            for (final entry in restoredEntries) {
              final line = entry.line;
              final targetItemId = line.itemId ?? entry.originalItemId;
              if (targetItemId != null && targetItemId > 0 && line.quantity > 0) {
                final itemReady = await _prepareItemForStockMoveRestoreInTxn(
                  txn,
                  rec,
                  itemId: targetItemId,
                  itemName: line.name,
                  txId: txId,
                  now: now,
                  warnedMissingItemIds: warnedMissingItemIds,
                );
                if (!itemReady) continue;
                await _applyStockMoveInTxn(
                  txn,
                  rec,
                  StockMove(
                    itemId: targetItemId,
                    quantity: line.baseQuantity,
                    kind: StockKind.sale,
                    unitPrice: line.normalizedUnitFactor > 1
                        ? line.unitPrice / line.normalizedUnitFactor
                        : line.unitPrice,
                    warehouseId: origWhId,
                    date: origTxDt,
                    createdAt: nowDt,
                    notes:
                        'إعادة خصم مخزون لاسترجاع فاتورة #${refLabel.isEmpty ? txId : refLabel} [#sale:$txId]',
                  ),
                );
              }
            }
          } else if (docKind == 'purchase') {
            final nowDt = DateTime.now();
            final origTxDt = safeParseNullableDateTime(tx['date']) ?? nowDt;
            final refLabel = '${tx['reference'] ?? ''}'.trim();
            final accIdRaw = tx['account_id'];
            final accId =
                accIdRaw is int ? accIdRaw : int.tryParse('$accIdRaw');
            for (final entry in restoredEntries) {
              final line = entry.line;
              final targetItemId = line.itemId ?? entry.originalItemId;
              if (targetItemId != null && targetItemId > 0 && line.quantity > 0) {
                final itemReady = await _prepareItemForStockMoveRestoreInTxn(
                  txn,
                  rec,
                  itemId: targetItemId,
                  itemName: line.name,
                  txId: txId,
                  now: now,
                  warnedMissingItemIds: warnedMissingItemIds,
                );
                if (!itemReady) continue;
                await _applyStockMoveInTxn(
                  txn,
                  rec,
                  StockMove(
                    itemId: targetItemId,
                    quantity: line.baseQuantity,
                    kind: StockKind.purchase,
                    unitPrice: line.normalizedUnitFactor > 1
                        ? line.unitPrice / line.normalizedUnitFactor
                        : line.unitPrice,
                    accountId: accId,
                    warehouseId: origWhId,
                    date: origTxDt,
                    createdAt: nowDt,
                    notes:
                        'مشتريات #${refLabel.isEmpty ? txId : refLabel} [#pur:$txId]',
                  ),
                );
              }
            }
            final restoredPurItems = <int>{
              for (final e in restoredEntries)
                if ((e.line.itemId ?? e.originalItemId) != null)
                  (e.line.itemId ?? e.originalItemId)!,
            };
            if (restoredPurItems.isNotEmpty) {
              await _recalculateWacForItemsInTxn(
                txn,
                rec,
                restoredPurItems,
                now: now,
              );
            }
            // استرجاع أي دفعة مقدمة مرافقة لفاتورة المشتريات
            final rawPayments = decodedMap['purchase_payments'];
            if (rawPayments is List) {
              for (final rp in rawPayments) {
                if (rp is! Map) continue;
                final comp = Map<String, Object?>.from(rp);
                comp.removeWhere((k, _) => k.startsWith('__'));
                await _ensureParentAccounts(txn, comp);
                // [H5] توحيد تعقيم المفاتيح الأجنبية وعزل workspace_id مع مسار sale_payments
                await _sanitizeOptionalForeignKeys(txn, 'transactions', comp);
                comp['workspace_id'] = requireWorkspaceId;
                comp['deleted_at'] = '';
                comp['deleted_by'] = null;
                comp['restore_op_id'] = '';
                comp['updated_at'] = now;
                await _upsertRowByIdNoReplace(txn, 'transactions', comp);
                final compIdRaw = comp['id'];
                final compId =
                    compIdRaw is int ? compIdRaw : int.tryParse('$compIdRaw');
                if (compId != null) {
                  await _restoreCashboxMovesForTxInTxn(txn, rec, compId);
                  await rec.record(
                    entityType: EntityKind.tx,
                    entityId: '$compId',
                    opType: OpKind.restore,
                    payload: Map<String, Object?>.from(comp)
                      ..['items'] = const <Map<String, Object?>>[],
                    parentOpId: '',
                  );
                }
              }
            }
          } else if (docKind == 'purchase_return' && restoredEntries.isNotEmpty) {
            final nowDt = DateTime.now();
            final origTxDt = safeParseNullableDateTime(tx['date']) ?? nowDt;
            final accIdRaw = tx['account_id'];
            final accId =
                accIdRaw is int ? accIdRaw : int.tryParse('$accIdRaw');
            for (final entry in restoredEntries) {
              final line = entry.line;
              final targetItemId = line.itemId ?? entry.originalItemId;
              if (targetItemId != null && targetItemId > 0 && line.quantity > 0) {
                final itemReady = await _prepareItemForStockMoveRestoreInTxn(
                  txn,
                  rec,
                  itemId: targetItemId,
                  itemName: line.name,
                  txId: txId,
                  now: now,
                  warnedMissingItemIds: warnedMissingItemIds,
                );
                if (!itemReady) continue;
                await _applyStockMoveInTxn(
                  txn,
                  rec,
                  StockMove(
                    itemId: targetItemId,
                    quantity: line.baseQuantity,
                    kind: StockKind.purchaseReturn,
                    unitPrice: line.normalizedUnitFactor > 1
                        ? line.unitPrice / line.normalizedUnitFactor
                        : line.unitPrice,
                    accountId: accId,
                    warehouseId: origWhId,
                    date: origTxDt,
                    createdAt: nowDt,
                    notes: 'مرتجع مشتريات (استرجاع من المهملات) [#pret:$txId]',
                  ),
                  allowNegativeOverride: true,
                );
              }
            }
            final restoredPretItems = <int>{
              for (final e in restoredEntries)
                if ((e.line.itemId ?? e.originalItemId) != null)
                  (e.line.itemId ?? e.originalItemId)!,
            };
            if (restoredPretItems.isNotEmpty) {
              await _recalculateWacForItemsInTxn(
                txn,
                rec,
                restoredPretItems,
                now: now,
              );
            }
          } else if (restoredEntries.isNotEmpty &&
              (docKind == 'sale_return' ||
                  '${tx['original_tx_id'] ?? ''}'.trim().isNotEmpty)) {
            // (PR-2) استرجاع مرتجع محذوف: إعادة إرجاع كمياته للمخزون الأصلي بنفس
            // الوسم [#ret:<id>] فيبقى قابلاً للحذف/الاسترجاع مرات أخرى،
            // ويتعادل مع حركة العكس التي أحدثها الحذف سابقاً.
            final nowDt = DateTime.now();
            final origTxDt = safeParseNullableDateTime(tx['date']) ?? nowDt;
            for (final entry in restoredEntries) {
              final line = entry.line;
              final targetItemId = line.itemId ?? entry.originalItemId;
              if (targetItemId != null && targetItemId > 0 && line.quantity > 0) {
                final itemReady = await _prepareItemForStockMoveRestoreInTxn(
                  txn,
                  rec,
                  itemId: targetItemId,
                  itemName: line.name,
                  txId: txId,
                  now: now,
                  warnedMissingItemIds: warnedMissingItemIds,
                );
                if (!itemReady) continue;
                await _applyStockMoveInTxn(
                  txn,
                  rec,
                  StockMove(
                    itemId: targetItemId,
                    quantity: line.baseQuantity,
                    kind: StockKind.ret,
                    unitPrice: line.normalizedUnitFactor > 1
                        ? line.unitPrice / line.normalizedUnitFactor
                        : line.unitPrice,
                    warehouseId: origWhId,
                    date: origTxDt,
                    createdAt: nowDt,
                    notes: 'مرتجع مبيعات (استرجاع من المهملات) [#ret:$txId]',
                  ),
                );
              }
            }
          }

          if (docKind != 'purchase') {
            // استرجاع أي دفعة مقدمة مرافقة لفاتورة البيع الجزئي
            final rawSalePayments = decodedMap['sale_payments'];
            if (rawSalePayments is List) {
              for (final rp in rawSalePayments) {
                if (rp is! Map) continue;
                final comp = Map<String, Object?>.from(rp);
                comp.removeWhere((k, _) => k.startsWith('__'));
                await _ensureParentAccounts(txn, comp);
                await _sanitizeOptionalForeignKeys(txn, 'transactions', comp);
                comp['workspace_id'] = requireWorkspaceId;
                comp['deleted_at'] = '';
                comp['deleted_by'] = null;
                comp['restore_op_id'] = '';
                comp['updated_at'] = now;
                await _upsertRowByIdNoReplace(txn, 'transactions', comp);
                final compIdRaw = comp['id'];
                final compId =
                    compIdRaw is int ? compIdRaw : int.tryParse('$compIdRaw');
                if (compId != null) {
                  await _restoreCashboxMovesForTxInTxn(txn, rec, compId);
                  await rec.record(
                    entityType: EntityKind.tx,
                    entityId: '$compId',
                    opType: OpKind.restore,
                    payload: Map<String, Object?>.from(comp)
                      ..['items'] = const <Map<String, Object?>>[],
                    parentOpId: '',
                  );
                }
              }
            }
          }

          final rawLinkedVouchers = decodedMap['linked_vouchers'];
          if (rawLinkedVouchers is List) {
            for (final rv in rawLinkedVouchers) {
              if (rv is! Map) continue;
              final vMap = Map<String, Object?>.from(rv);
              vMap.removeWhere((k, _) => k.startsWith('__'));
              await _sanitizeOptionalForeignKeys(txn, 'vouchers', vMap);
              vMap['workspace_id'] = requireWorkspaceId;
              vMap['deleted_at'] = '';
              vMap['deleted_by'] = null;
              vMap['updated_at'] = now;
              await _upsertRowByIdNoReplace(txn, 'vouchers', vMap);
              final vIdRaw = vMap['id'];
              final vId = vIdRaw is int ? vIdRaw : int.tryParse('$vIdRaw');
              if (vId != null) {
                await rec.record(
                  entityType: EntityKind.voucher,
                  entityId: '$vId',
                  opType: OpKind.restore,
                  payload: Map<String, Object?>.from(vMap),
                );
              }
            }
          }
          await _restoreCashboxMovesForTxInTxn(txn, rec, txId);
          await rec.record(
            entityType: EntityKind.tx,
            entityId: '$txId',
            opType: OpKind.restore,
            payload: Map<String, Object?>.from(tx)
              ..['items'] = await _lineMaps(txn, txId),
            parentOpId: '',
          );
        }
      } else if (decoded is Map && decoded['id'] != null) {
        final trashWhStocks = decoded['__trash_warehouse_stocks'];
        final trashMoveIdsRaw = decoded['__trash_stock_move_ids'];
        final trashMoveIds = <int>[
          if (trashMoveIdsRaw is List)
            for (final v in trashMoveIdsRaw)
              if (v is int || int.tryParse('$v') != null)
                (v is int ? v : int.parse('$v')),
        ];
        final payload = Map<String, Object?>.from(decoded);
        // وسوم المزامنة الداخلية (مثل __sync_entity) ليست أعمدة حقيقية.
        payload.removeWhere((k, _) => k.startsWith('__'));
        // (سلامة السلة) جدول الحسابات هو الأب نفسه فلا يُتحقق منه؛ أما
        // العمليات والسندات والأصناف فتُتحقق قبل أي إدخال أو إلغاء حذف.
        if (store != 'accounts') {
          await _ensureParentAccounts(txn, payload);
        }
        await _sanitizeOptionalForeignKeys(txn, store, payload);
        // إن كان السجل الأصلي ما زال موجودًا (soft delete)، نُلغِ deleted_at.
        final id = payload['id'];
        final exists = await txn.query(
          store,
          where: 'id = ?',
          whereArgs: [id],
          limit: 1,
        );
        if (exists.isNotEmpty) {
          final preItemDeletedAt =
              store == 'items' ? '${exists.first['deleted_at'] ?? ''}'.trim() : '';
          final upd = <String, Object?>{
            'deleted_at': '',
            'restore_op_id': '',
            'updated_at': now,
          };
          if (store == 'accounts' ||
              store == 'items' ||
              store == 'vouchers' ||
              store == 'transactions' ||
              store == 'item_categories') {
            upd['deleted_by'] = null;
          }
          if (store == 'items') {
            upd['is_deleted'] = 0;
            upd['is_active'] = 1;
            upd['category_id'] = payload['category_id'];
            upd['section_id'] = payload['section_id'];
          } else if (store == 'item_categories') {
            upd['parent_id'] = payload['parent_id'];
            upd['section_id'] = payload['section_id'];
          }
          await txn.update(
            store,
            upd,
            where: 'id = ?',
            whereArgs: [id],
          );
          final restored = (await txn.query(
            store,
            where: 'id = ?',
            whereArgs: [id],
            limit: 1,
          ))
              .first;
          final idInt = id is int ? id : int.tryParse('$id');
          if (store == 'items' && idInt != null) {
            await _restoreItemStockCascadeInTxn(
              txn,
              itemId: idInt,
              trashMoveIds: trashMoveIds,
              preDeletedAt: preItemDeletedAt,
              trashWhStocksRaw: trashWhStocks,
              fallbackQty: (restored['quantity'] as num?)?.toDouble() ?? 0.0,
              fallbackMinQty:
                  (restored['min_quantity'] as num?)?.toDouble() ?? 0.0,
              now: now,
            );
          } else if (store == 'transactions' && idInt != null) {
            await _restoreCashboxMovesForTxInTxn(txn, rec, idInt);
          } else if (store == 'vouchers' &&
              restored['status'] == 'approved' &&
              restored['tx_id'] != null) {
            final linkedRaw = restored['tx_id'];
            final linkedTxId =
                linkedRaw is int ? linkedRaw : int.tryParse('$linkedRaw');
            if (linkedTxId != null) {
              final linkedRows = await txn.query(
                'transactions',
                where: 'id = ?',
                whereArgs: [linkedTxId],
                limit: 1,
              );
              if (linkedRows.isNotEmpty) {
                final txPatch = <String, Object?>{
                  'deleted_at': '',
                  'deleted_by': null,
                  'restore_op_id': '',
                  'status': 'done',
                  'updated_at': now,
                };
                await txn.update(
                  'transactions',
                  txPatch,
                  where: 'id = ?',
                  whereArgs: [linkedTxId],
                );
                await _restoreCashboxMovesForTxInTxn(txn, rec, linkedTxId);
                await rec.record(
                  entityType: EntityKind.tx,
                  entityId: '$linkedTxId',
                  opType: OpKind.restore,
                  payload: {
                    ...linkedRows.first,
                    ...txPatch,
                    'items': await _lineMaps(txn, linkedTxId),
                  },
                );
              } else {
                // [LED-H3] تحويل السند إلى مسودة إذا فُقد قيده المالي المرتبط حتى لا يبقى معتمداً بلا أثر دفتري
                await txn.update(
                  'vouchers',
                  {'status': 'draft', 'tx_id': null, 'updated_at': now},
                  where: 'id = ?',
                  whereArgs: [id],
                );
                restored['status'] = 'draft';
                restored['tx_id'] = null;
                debugPrint(
                  'restoreFromTrash warning: voucher#$id downgraded to draft because linked tx#$linkedTxId is missing.',
                );
                await logActivityTx(
                  txn,
                  'تحذير: استرجاع السند #${restored['number'] ?? id} كمسودة لفقدان قيده المالي المرتبط (#$linkedTxId)',
                  'voucher',
                  '$id',
                );
              }
            }
          }
          final restoreOpPayload = Map<String, Object?>.from(restored);
          if (store == 'items') {
            if (trashMoveIds.isNotEmpty) {
              restoreOpPayload['__trash_stock_move_ids'] = trashMoveIds;
            }
            if (trashWhStocks is List && trashWhStocks.isNotEmpty) {
              restoreOpPayload['__trash_warehouse_stocks'] = trashWhStocks;
            }
          }
          await rec.record(
            entityType: _entityKindFor(store),
            entityId: '$id',
            opType: OpKind.restore,
            payload: restoreOpPayload,
          );
        } else {
          payload.remove('deleted_at');
          payload.remove('deleted_by');
          payload['updated_at'] = now;
          if (store == 'items') {
            payload['is_deleted'] = 0;
            payload['is_active'] = 1;
          }
          await _upsertRowByIdNoReplace(txn, store, payload);
          final idInt = id is int ? id : int.tryParse('$id');
          if (store == 'items' && idInt != null) {
            await _restoreItemStockCascadeInTxn(
              txn,
              itemId: idInt,
              trashMoveIds: trashMoveIds,
              preDeletedAt: '',
              trashWhStocksRaw: trashWhStocks,
              fallbackQty: (payload['quantity'] as num?)?.toDouble() ?? 0.0,
              fallbackMinQty:
                  (payload['min_quantity'] as num?)?.toDouble() ?? 0.0,
              now: now,
            );
          } else if (store == 'transactions' && idInt != null) {
            await _restoreCashboxMovesForTxInTxn(txn, rec, idInt);
          } else if (store == 'vouchers' &&
              payload['status'] == 'approved' &&
              payload['tx_id'] != null) {
            final linkedRaw = payload['tx_id'];
            final linkedTxId =
                linkedRaw is int ? linkedRaw : int.tryParse('$linkedRaw');
            if (linkedTxId != null) {
              final linkedRows = await txn.query(
                'transactions',
                where: 'id = ?',
                whereArgs: [linkedTxId],
                limit: 1,
              );
              if (linkedRows.isNotEmpty) {
                final txPatch = <String, Object?>{
                  'deleted_at': '',
                  'deleted_by': null,
                  'restore_op_id': '',
                  'status': 'done',
                  'updated_at': now,
                };
                await txn.update(
                  'transactions',
                  txPatch,
                  where: 'id = ?',
                  whereArgs: [linkedTxId],
                );
                await _restoreCashboxMovesForTxInTxn(txn, rec, linkedTxId);
                await rec.record(
                  entityType: EntityKind.tx,
                  entityId: '$linkedTxId',
                  opType: OpKind.restore,
                  payload: {
                    ...linkedRows.first,
                    ...txPatch,
                    'items': await _lineMaps(txn, linkedTxId),
                  },
                );
              } else {
                // [LED-H3] تحويل السند إلى مسودة إذا فُقد قيده المالي المرتبط حتى لا يبقى معتمداً بلا أثر دفتري
                await txn.update(
                  'vouchers',
                  {'status': 'draft', 'tx_id': null, 'updated_at': now},
                  where: 'id = ?',
                  whereArgs: [id],
                );
                payload['status'] = 'draft';
                payload['tx_id'] = null;
                debugPrint(
                  'restoreFromTrash warning: voucher#$id downgraded to draft because linked tx#$linkedTxId is missing.',
                );
                await logActivityTx(
                  txn,
                  'تحذير: استرجاع السند #${payload['number'] ?? id} كمسودة لفقدان قيده المالي المرتبط (#$linkedTxId)',
                  'voucher',
                  '$id',
                );
              }
            }
          }
          final restorePayload = Map<String, Object?>.from(payload);
          if (store == 'items') {
            if (trashMoveIds.isNotEmpty) {
              restorePayload['__trash_stock_move_ids'] = trashMoveIds;
            }
            if (trashWhStocks is List && trashWhStocks.isNotEmpty) {
              restorePayload['__trash_warehouse_stocks'] = trashWhStocks;
            }
          }
          await rec.record(
            entityType: _entityKindFor(store),
            entityId: '$id',
            opType: OpKind.restore,
            payload: restorePayload,
          );
        }
      }
      await txn.delete('trash', where: 'id = ?', whereArgs: [trashId]);
    });
    await logActivity('استرجاع من سلة المهملات', store, '$trashId');
  }

  Future<void> _restoreItemStockCascadeInTxn(
    DatabaseExecutor txn, {
    required int itemId,
    required List<int> trashMoveIds,
    required String preDeletedAt,
    required Object? trashWhStocksRaw,
    required double fallbackQty,
    required double fallbackMinQty,
    required String now,
  }) async {
    final ws = requireWorkspaceId;
    await AppDatabase.runWithStockMoveResetAllowed(txn, () async {
      if (trashMoveIds.isNotEmpty) {
        final ph = List.filled(trashMoveIds.length, '?').join(',');
        await txn.update(
          'stock_moves',
          {'deleted_at': ''},
          where:
              "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND item_id = ? AND id IN ($ph) AND COALESCE(TRIM(deleted_at), '') != ''",
          whereArgs: [ws, ws, itemId, ...trashMoveIds],
        );
      } else if (preDeletedAt.isNotEmpty) {
        await txn.update(
          'stock_moves',
          {'deleted_at': ''},
          where:
              "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND item_id = ? AND deleted_at = ?",
          whereArgs: [ws, ws, itemId, preDeletedAt],
        );
      }
    });

    final existingWs = await txn.query(
      'warehouse_stocks',
      columns: const ['id'],
      where: 'workspace_id = ? AND item_id = ?',
      whereArgs: [ws, itemId],
      limit: 1,
    );
    if (existingWs.isNotEmpty) return;

    var restoredAnyWh = false;
    if (trashWhStocksRaw is List) {
      for (final entry in trashWhStocksRaw) {
        if (entry is! Map) continue;
        final m = Map<String, Object?>.from(entry);
        final whId = (m['warehouse_id'] is num)
            ? (m['warehouse_id'] as num).toInt()
            : int.tryParse('${m['warehouse_id'] ?? ''}');
        if (whId == null || whId <= 0) continue;
        final whAlive = await txn.query(
          'warehouses',
          columns: const ['id'],
          where: "id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
          whereArgs: [whId],
          limit: 1,
        );
        if (whAlive.isEmpty) continue;
        final qty = StockLedgerMath.roundQty(
          (m['quantity'] is num)
              ? (m['quantity'] as num).toDouble()
              : (double.tryParse('${m['quantity'] ?? 0}') ?? 0.0),
        );
        final minQty = StockLedgerMath.roundQty(
          (m['min_quantity'] is num)
              ? (m['min_quantity'] as num).toDouble()
              : (double.tryParse('${m['min_quantity'] ?? 0}') ?? 0.0),
        );
        final candId = (m['id'] is num)
            ? (m['id'] as num).toInt()
            : int.tryParse('${m['id'] ?? ''}');
        var rowId = candId ?? newGlobalId();
        final pkExists = await txn.query(
          'warehouse_stocks',
          columns: const ['id'],
          where: 'id = ?',
          whereArgs: [rowId],
          limit: 1,
        );
        if (pkExists.isNotEmpty) rowId = newGlobalId();
        await txn.insert('warehouse_stocks', {
          'id': rowId,
          'workspace_id': ws,
          'warehouse_id': whId,
          'item_id': itemId,
          'quantity': qty,
          'min_quantity': minQty,
          'updated_at': now,
        });
        restoredAnyWh = true;
      }
    }
    if (!restoredAnyWh) {
      final mainWhId = await _resolveCanonicalMainWarehouseIdInTxn(txn);
      if (mainWhId != null) {
        await txn.insert('warehouse_stocks', {
          'id': newGlobalId(),
          'workspace_id': ws,
          'warehouse_id': mainWhId,
          'item_id': itemId,
          'quantity': StockLedgerMath.roundQty(fallbackQty),
          'min_quantity': StockLedgerMath.roundQty(fallbackMinQty),
          'updated_at': now,
        });
      }
    }
  }

  EntityKind _entityKindFor(String table) => switch (table) {
        'accounts' => EntityKind.account,
        'transactions' => EntityKind.tx,
        'items' => EntityKind.item,
        'vouchers' => EntityKind.voucher,
        'users' => EntityKind.user,
        'user_permissions' => EntityKind.userPermission,
        'work_shifts' => EntityKind.workShift,
        'sections' => EntityKind.section,
        'reminders' => EntityKind.reminder,
        'conversations' => EntityKind.conversation,
        'messages' => EntityKind.message,
        'item_categories' => EntityKind.itemCategory,
        'stock_moves' => EntityKind.stockMove,
        'cashboxes' => EntityKind.cashbox,
        'cashbox_moves' => EntityKind.cashboxMove,
        'expense_categories' => EntityKind.expenseCategory,
        'warehouses' => EntityKind.warehouse,
        'warehouse_stocks' => EntityKind.warehouseStock,
        'warehouse_transfers' => EntityKind.warehouseTransfer,
        'employees' => EntityKind.employee,
        'employee_ledger' => EntityKind.employeeLedger,
        _ => EntityKind.tx,
      };

  /// حذف عنصر واحد من السلة نهائيًا.
  ///
  /// (تنظيف متتالٍ) إن كان المحذوف **حساباً** تُمسح معه كل حمولات السلة
  /// التي تُحيل إليه (عمليات/سندات) حتى لا تبقى أزرار «استرجاع» ميتة
  /// لسجلات فقدت أباها إلى الأبد.
  Future<void> deleteFromTrash(int trashId) async {
    await _ensureCan('delete_tx');
    final db = await _db;
    final rows = await db.query('trash',
        where: 'id = ?', whereArgs: [trashId], limit: 1);
    final store = rows.isEmpty ? '' : '${rows.first['store'] ?? ''}';
    var accountId = 0;
    if (store == 'accounts' && rows.isNotEmpty) {
      Object? decoded;
      try {
        decoded = jsonDecode('${rows.first['payload'] ?? ''}');
      } catch (_) {
        decoded = null;
      }
      final row = _trashRowOf(decoded);
      final id = row?['id'];
      accountId = id is int ? id : int.tryParse('$id') ?? 0;
    }
    await db.transaction((txn) async {
      await txn.delete('trash', where: 'id = ?', whereArgs: [trashId]);
      if (accountId > 0) {
        await _purgeTrashReferencingAccount(txn, accountId);
        await _purgeSoftDeletedAccounts(txn, onlyAccountId: accountId);
      }
    });
  }

  /// يحذف نهائياً الحسابات المحذوفة ناعماً التي لا ترتبط بأي حركات أو سندات نشطة
  /// حتى لا تبقى في جدول الحسابات أو تتراكم في الإحصائيات والنسخ الاحتياطية.
  Future<int> _purgeSoftDeletedAccounts(
    DatabaseExecutor ex, {
    int? onlyAccountId,
  }) async {
    final whereAcc = onlyAccountId != null
        ? "id = ? AND COALESCE(TRIM(deleted_at), '') <> '' AND LOWER(TRIM(deleted_at)) <> 'null'"
        : "COALESCE(TRIM(deleted_at), '') <> '' AND LOWER(TRIM(deleted_at)) <> 'null'";
    final argsAcc = onlyAccountId != null ? <Object?>[onlyAccountId] : null;
    final candidates = await ex.query(
      'accounts',
      columns: ['id'],
      where: whereAcc,
      whereArgs: argsAcc,
    );
    var purged = 0;
    for (final c in candidates) {
      final accId = (c['id'] as num?)?.toInt();
      if (accId == null || accId <= 0) continue;
      final purgeWs = requireWorkspaceId;
      final activeTx = Sqflite.firstIntValue(await ex.rawQuery(
            "SELECT COUNT(*) FROM transactions WHERE (account_id = ? OR from_id = ? OR to_id = ?) AND (deleted_at IS NULL OR TRIM(deleted_at) = '' OR LOWER(TRIM(deleted_at)) = 'null') AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
            [accId, accId, accId, purgeWs, purgeWs],
          )) ??
          0;
      final activeVouchers = Sqflite.firstIntValue(await ex.rawQuery(
            "SELECT COUNT(*) FROM vouchers WHERE account_id = ? AND (deleted_at IS NULL OR TRIM(deleted_at) = '' OR LOWER(TRIM(deleted_at)) = 'null') AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
            [accId, purgeWs, purgeWs],
          )) ??
          0;
      final anyStockMoves = Sqflite.firstIntValue(await ex.rawQuery(
            "SELECT COUNT(*) FROM stock_moves WHERE account_id = ? AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
            [accId, purgeWs, purgeWs],
          )) ??
          0;
      if (activeTx > 0 || activeVouchers > 0 || anyStockMoves > 0) continue;
      await ex.delete(
        'transactions',
        where: 'account_id = ? OR from_id = ? OR to_id = ?',
        whereArgs: [accId, accId, accId],
      );
      await ex.delete(
        'vouchers',
        where: 'account_id = ?',
        whereArgs: [accId],
      );
      await ex.delete(
        'reminders',
        where: 'account_id = ?',
        whereArgs: [accId],
      );
      purged += await ex.delete('accounts', where: 'id = ?', whereArgs: [accId]);
    }
    return purged;
  }

  /// (تنظيف متتالٍ) يمسح كل حمولات السلة التي تُحيل إلى [accountId] ويعيد
  /// عدد الصفوف المُزالة. الحمولات من نوع `accounts` تُترك (ليست أبناءً).
  Future<int> _purgeTrashReferencingAccount(
    DatabaseExecutor ex,
    int accountId,
  ) async {
    final rows = await ex.query('trash');
    var removed = 0;
    for (final r in rows) {
      if ('${r['store'] ?? ''}' == 'accounts') continue;
      Object? decoded;
      try {
        decoded = jsonDecode('${r['payload'] ?? ''}');
      } catch (_) {
        continue;
      }
      final row = _trashRowOf(decoded);
      if (row == null) continue;
      for (final col in _parentAccountColumns) {
        final v = row[col];
        final id = v is int ? v : int.tryParse('${v ?? ''}') ?? 0;
        if (id > 0 && id == accountId) {
          removed +=
              await ex.delete('trash', where: 'id = ?', whereArgs: [r['id']]);
          break;
        }
      }
    }
    return removed;
  }

  Future<void> emptyTrash() async {
    await _ensureCan('delete_tx');
    final db = await _db;
    await db.transaction((txn) async {
      await txn.delete('trash');
      await _purgeSoftDeletedAccounts(txn);
    });
    await logActivity('تفريغ سلة المهملات', 'trash', '');
  }

  Future<void> clearActivity() async {
    _ensureNotVisitMode();
    final db = await _db;
    await db.delete('activity');
  }

  // ==================== النسخ الاحتياطي ====================

  /// الجداول الدائمة التي تدخل في النسخة.
  ///
  /// نُبقي `trash` و`notifications` خارج النسخة عمدًا: الأولى سجل محلي
  /// للعناصر المحذوفة والثانية تنبيهات مشتقة/مؤقتة، ويُفرغان عند الاستعادة
  /// حتى لا تظهر إحالات قديمة بعد استبدال قاعدة البيانات. أما `activity` و
  /// `templates` فهما بيانات مفيدة للمستخدم ولذلك تُحفظ.
  static const backupTables = [
    'accounts',
    'transactions',
    'transaction_items',
    'vouchers',
    'currencies',
    'categories',
    'sections',
    'item_categories',
    'users',
    'user_permissions',
    'work_shifts',
    'conversations',
    'messages',
    'activity',
    'settings',
    'items',
    'stock_moves',
    'cashboxes',
    'expense_categories',
    'cashbox_moves',
    'warehouses',
    'warehouse_stocks',
    'warehouse_transfers',
    'warehouse_transfer_items',
    'employees',
    'employee_ledger',
    'pharmacy_drugs',
    'pharmacy_batches',
    'pharmacy_invoices',
    'pharmacy_invoice_lines',
    'pharmacy_purchases',
    'pharmacy_shifts',
    'pharmacy_movements',
    'reminders',
    'templates',
  ];

  /// ترتيب الإدخال مستقل عن ترتيب مفاتيح JSON، ويحافظ على المفاتيح الأجنبية.
  static const _importOrder = [
    'currencies',
    'categories',
    'users',
    'user_permissions',
    'cashboxes',
    'expense_categories',
    'warehouses',
    'employees',
    'work_shifts',
    'accounts',
    'transactions',
    // (2026-09-24) الأقسام قبل الفئات: section_id مفتاح أجنبي إلى sections
    // — كانت sections غائبة تماماً عن مسار الاستعادة.
    'sections',
    'item_categories',
    'items',
    'warehouse_stocks',
    'warehouse_transfers',
    'warehouse_transfer_items',
    'transaction_items',
    'vouchers',
    'cashbox_moves',
    'employee_ledger',
    'pharmacy_drugs',
    'pharmacy_batches',
    'pharmacy_invoices',
    'pharmacy_invoice_lines',
    'pharmacy_purchases',
    'pharmacy_shifts',
    'pharmacy_movements',
    'reminders',
    'conversations',
    'messages',
    'stock_moves',
    'templates',
    'settings',
    'activity',
  ];

  /// الجداول التي تعتمد على معرف SQLite ثابت عند نقل نسخة نكسورا.
  static const _stableIdTables = [
    'accounts',
    'transactions',
    'transaction_items',
    'vouchers',
    'cashboxes',
    'cashbox_moves',
    'expense_categories',
    'warehouses',
    'warehouse_stocks',
    'warehouse_transfers',
    'warehouse_transfer_items',
    'employees',
    'employee_ledger',
    'pharmacy_drugs',
    'pharmacy_batches',
    'pharmacy_invoices',
    'pharmacy_invoice_lines',
    'pharmacy_purchases',
    'pharmacy_shifts',
    'pharmacy_movements',
    'reminders',
    'categories',
    'sections',
    'item_categories',
    'users',
    'work_shifts',
    'conversations',
    'messages',
    'activity',
    'items',
    'stock_moves',
    'templates',
  ];

  /// أسماء أعمدة شائعة بصيغة camelCase في ملفات JSON.
  static const _columnAliases = <String, String>{
    'accountId': 'account_id',
    'accountKind': 'account_kind',
    'transactionId': 'tx_id',
    'transaction_id': 'tx_id',
    'openingBalance': 'opening_balance',
    'fromId': 'from_id',
    'toId': 'to_id',
    'buyPrice': 'buy_price',
    'sellPrice': 'sell_price',
    'minQuantity': 'min_quantity',
    'excludeFromShortages': 'exclude_from_shortages',
    'expiryDate': 'expiry_date',
    'costPrice': 'cost_price',
    'costCurrency': 'cost_currency',
    'docKind': 'doc_kind',
    'isSuspended': 'is_suspended',
    'suspendedAt': 'suspended_at',
    'suspendedReason': 'suspended_reason',
    'suspendedBy': 'suspended_by',
    'dueAt': 'due_at',
    'repeatRule': 'repeat_rule',
    'notifyLocally': 'notify_locally',
    'notifiedAt': 'notified_at',
    'categoryId': 'category_id',
    'conversationId': 'conversation_id',
    'createdAt': 'created_at',
    'updatedAt': 'updated_at',
    'userName': 'user_name',
    'refType': 'ref_type',
    'refId': 'ref_id',
    'isMe': 'is_me',
    'itemId': 'item_id',
    'unitPrice': 'unit_price',
    'txId': 'tx_id',
  };

  /// كل بيانات التطبيق في خريطة واحدة قابلة للتحويل إلى JSON.
  ///
  /// [withImages] يضمّن صور العمليات والحسابات والأصناف مرمّزة base64 داخل
  /// الملف، فلا تضيع عند النقل إلى هاتف آخر.
  /// نسخة احتياطية محلية فقط (تُحفظ داخل مجلد التطبيق) — متاحة لكل
  /// الأجهزة بمن فيهم الأعضاء بلا صلاحية تصدير: الملف لا يغادر الجهاز،
  /// ولا يمكن استيراده في مجموعة أخرى بفضل بصمة المجموعة.
  Future<Map<String, Object?>> exportForLocalBackup({
    bool withImages = false,
  }) =>
      exportAll(withImages: false, localOnly: true);

  /// هل يملك الحساب الحالي صلاحية التصدير والاستيراد (النسخ والاستعادة)؟
  /// محصور حصراً بحساب مدير المنشأة (Owner / Admin) والحساب الفردي المستقل،
  /// ويُحجب بالكامل عن الكاشير والموظفين وأجهزة الأعضاء.
  Future<bool> canAccessBackupAndRestore() async {
    final mode = await workspaceMode();
    if (mode == 'member') return false;
    final owner = await isWorkspaceOwner();
    if (mode != 'standalone' && !owner) return false;
    final me = await currentUser();
    if (me != null) {
      if (!me.active) return false;
      if (me.role != UserRole.admin && me.role != UserRole.agent) {
        return false;
      }
    }
    final perms = await effectivePermissions();
    if (!perms.isAdmin) return false;
    return true;
  }

  /// تاريخ أحدث حركة مسجلة حالياً في قاعدة البيانات المحلية (لفحص تعارض الاستعادة).
  Future<DateTime?> latestTransactionTime() async {
    final db = await _db;
    return latestTransactionTimeFromDb(db, workspaceId: requireWorkspaceId);
  }

  /// استخراج تاريخ أحدث حركة من أي اتصال قاعدة بيانات مفتوح.
  static Future<DateTime?> latestTransactionTimeFromDb(
    DatabaseExecutor db, {
    String? workspaceId,
  }) async {
    try {
      final ws = (workspaceId ?? '').trim();
      final rows = ws.isNotEmpty
          ? await db.rawQuery('''
              SELECT date, created_at, updated_at
              FROM transactions
              WHERE COALESCE(deleted_at, '') = ''
                AND (COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? OR ? = 'default' OR COALESCE(NULLIF(TRIM(workspace_id), ''), 'default') = 'default')
            ''', [ws, ws, ws])
          : await db.rawQuery('''
              SELECT date, created_at, updated_at
              FROM transactions
              WHERE COALESCE(deleted_at, '') = ''
            ''');
      DateTime? latest;
      for (final r in rows) {
        for (final col in ['updated_at', 'created_at', 'date']) {
          final raw = '${r[col] ?? ''}'.trim();
          if (raw.isEmpty) continue;
          final parsed = safeParseNullableDateTime(raw);
          if (parsed != null && (latest == null || parsed.isAfter(latest))) {
            latest = parsed;
          }
        }
      }
      return latest;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, Object?>> exportAll({
    bool withImages = false,
    bool localOnly = false,
  }) async {
    if (!localOnly) {
      final me = await currentUser();
      if (me != null &&
          (!me.active ||
              (me.role != UserRole.admin && me.role != UserRole.agent))) {
        throw StateError(
          'عمليات النسخ الاحتياطي والتصدير متاحة حصراً لمدير المنشأة أو الحساب الفردي.',
        );
      }
      await _ensureCan('export');
    }
    final db = await _db;
    final data = <String, Object?>{};
    for (final t in backupTables) {
      try {
        final rows = await db.query(t);
        if (t == 'settings') {
          // تضمين شعار المنشأة المضغوط والآمن (org.icon.b64) مع استبعاد المسارات المحلية والكتل الضخمة
          final exportedSettings = <Map<String, Object?>>[];
          var hasOrgIcon = false;
          var fallbackLogoPath = '';
          for (final r in rows) {
            final k = '${r['key'] ?? ''}';
            final v = '${r['value'] ?? ''}'.trim();
            if (k == 'logo') {
              fallbackLogoPath = v;
              continue;
            }
            if (k == 'logoBase64') continue;
            if (k == 'org.icon.b64') {
              hasOrgIcon = v.isNotEmpty;
              if (v.isEmpty) continue;
              final compact = await MediaPaths.compactOrgLogoBase64String(v);
              exportedSettings.add({'key': 'org.icon.b64', 'value': compact});
              continue;
            }
            exportedSettings.add(r);
          }
          if (!hasOrgIcon && fallbackLogoPath.isNotEmpty) {
            try {
              final f = File(MediaPaths.toAbsolute(fallbackLogoPath));
              if (f.existsSync()) {
                final bytes = await f.readAsBytes();
                final compact = await MediaPaths.encodeCompactOrgLogoBase64(bytes);
                if (compact.isNotEmpty) {
                  exportedSettings.add({'key': 'org.icon.b64', 'value': compact});
                }
              }
            } catch (e, st) {
              DiagnosticLogger.instance.recordError('repo.L12468', e, stackTrace: st);
            }
          }
          data[t] = exportedSettings;
        } else {
          data[t] = rows;
        }
      } catch (e) {
        throw StateError('تعذّر تصدير جدول $t؛ لم تُنشأ نسخة ناقصة: $e');
      }
    }

    // (قانون حجم البيانات) يُمنع تضمين الصور داخل النسخ الاحتياطية حفاظاً على
    // صغر حجم البيانات والمساحة السحابية.
    const images = <String, String>{};

    // بصمة المجموعة: معرّف جهاز المدير (المالك) يميّز كل مجموعة عن غيرها،
    // فلا تُستورد نسخة احتياطية صادرة من مجموعة أخرى.
    return {
      'app': 'nexora',
      'format': 2,
      'db_version': AppDatabase.schemaVersion,
      'created_at': DateTime.now().toIso8601String(),
      'group_fingerprint': await _groupFingerprint(),
      'workspace_mode': await workspaceMode(),
      'data': data,
      'images': images,
    };
  }

  /// معرّف جهاز مالك المجموعة (يُميّز المجموعة). فارغ إن لم يوجد مالك.
  Future<String> _groupFingerprint() async {
    final db = await _db;
    final owner = await db.query('devices',
        columns: ['id'], where: 'is_owner = 1', limit: 1);
    return owner.isEmpty ? '' : (owner.first['id'] as String? ?? '');
  }

  /// يستبدل كل البيانات بمحتوى نسخة احتياطية ذرّيًا.
  ///
  /// اختلاف ترتيب الجداول لا يؤثر؛ أما الصف غير الصالح أو المرجع المفقود
  /// فيفشل العملية كلها ويعيد SQLite الحالة السابقة بدل استعادة جزئية صامتة.
  Future<int> importAll(
    Map<String, Object?> backup, {
    bool allowCrossFingerprint = false,
  }) async {
    _ensureNotVisitMode();
    if (!await canAccessBackupAndRestore()) {
      throw const BackupImportException(
        'عمليات الاستيراد والاستعادة متاحة حصراً لمدير المنشأة أو الحساب الفردي.',
      );
    }
    await _ensureCan('manage_backup');
    final db = await _db;
    final mode = await workspaceMode();
    // داخل مجموعة: الاستعادة (محلية أو من Google) حكر على جهاز المدير —
    // العضو يستعيد نسخة قديمة فتتضارب دفاتره مع بقية الأجهزة عند المزامنة.
    if (mode == 'member') {
      throw const BackupImportException(
        'استعادة نسخة احتياطية داخل المجموعة متاحة لجهاز المدير فقط — '
        'وتُزامن بياناتها تلقائياً إلى بقية الأجهزة.',
      );
    }
    if (WorkspaceMode.parse(mode).isHost && !await isWorkspaceOwner()) {
      throw const BackupImportException(
        'استعادة نسخة احتياطية متاحة لجهاز المدير فقط.',
      );
    }
    // داخل مجموعة: تُرفض أي نسخة غير صادرة من المجموعة نفسها — استيراد
    // بيانات غريبة يفسد دفاتر كل الأجهزة عند أول مزامنة.
    // يستثنى من ذلك استرداد مساحة عمل المالك نفسه عبر حساب Google (allowCrossFingerprint).
    if (!allowCrossFingerprint && (mode == 'member' || mode == 'host')) {
      final ourFp = await _groupFingerprint();
      final theirFp = (backup['group_fingerprint'] as String?) ?? '';
      if (ourFp.isNotEmpty && theirFp != ourFp) {
        throw const BackupImportException(
          'هذه النسخة الاحتياطية غير صادرة من مجموعتك — '
          'لا يُسمح باستيراد نسخة من خارج المجموعة.',
        );
      }
    }
    final data = _normalize(backup);
    if (data.isEmpty) {
      throw const BackupImportException(
        'ملف غير صالح أو لا يحتوي جداول مفهومة.',
      );
    }

    // تفعيل المفاتيح الأجنبية أيضًا في قواعد الاختبار/القواعد المحقونة.
    await db.execute('PRAGMA foreign_keys = ON');
    final createdFiles = <File>[];

    try {
      // الصور خارج SQLite، لذلك نسجل الملفات الجديدة ونحذفها إذا فشلت المعاملة.
      final remap = await _restoreImages(backup, createdFiles);
      final isNexora = backup['app'] == 'nexora';

      return await db.transaction((txn) async {
        await AppDatabase.runWithStockMoveResetAllowed(txn, () async {
          for (final table in [
            'messages',
            'conversations',
            'activity',
            'stock_moves',
            'item_valuations',
            'warehouse_transfer_items',
            'warehouse_transfers',
            'warehouse_stocks',
            'warehouses',
            'cashbox_moves',
            'cashboxes',
            'expense_categories',
            'employee_ledger',
            'employees',
            'pharmacy_movements',
            'pharmacy_shifts',
            'pharmacy_purchases',
            'pharmacy_invoice_lines',
            'pharmacy_invoices',
            'pharmacy_batches',
            'pharmacy_drugs',
            'transaction_items',
            'items',
            'vouchers',
            'reminders',
            'work_shifts',
            'transactions',
            'accounts',
            'categories',
            'item_categories',
            'user_permissions',
            'users',
            'currencies',
            'settings',
            'templates',
            'trash',
            'notifications',
            'sections',
          ]) {
            try {
              await txn.delete(table);
            } catch (_) {
              if (table != 'user_permissions' &&
                  !table.startsWith('pharmacy_')) {
                rethrow;
              }
            }
          }
        });
        // استعادة نظيفة: صفوف الطابور المعلقة تشير لعمليات ما قبل الاستعادة
        // وقد تتضارب مع الحالة المستعادة — تُلغى، وresyncAllToGroup يعيد
        // جدولة كل البيانات المستعادة كعمليات جديدة. مؤشر السحب السحابي
        // يُصفَّر أيضاً (السحب idempotent فلا ضرر من إعادة الجلب).
        try {
          await txn.delete('sync_queue',
              where: 'status IN (?, ?)', whereArgs: ['pending', 'syncing']);
          await txn.delete('sync_meta',
              where: "key LIKE 'last_synced_cursor%' OR key LIKE 'lastCloudTs:%' OR key LIKE 'lastRosterPush:%'");
        } catch (e, st) {
          // قواعد قديمة بلا جداول مزامنة.
          DiagnosticLogger.instance.recordError('repo.c5', e, stackTrace: st);
        }

        // (2026-09-24) معرّفات الأقسام المعروفة: تُستخدم لإفراغ أي مرجع
        // يتيم (section_id لقسم لم يصل بعد) بدل إسقاط الاستعادة كلها.
        final sectionRows = await txn.query('sections', columns: ['id']);
        final knownSectionIds = <Object?>{for (final r in sectionRows) r['id']};

        var imported = 0;
        for (final table in _importOrder) {
          final rows = data[table];
          if (rows == null) continue;
          final cols = await _columnsOf(txn, table);
          if (cols.isEmpty) {
            throw BackupImportException(
              'جدول غير مدعوم أثناء الاستعادة: $table',
            );
          }

          for (var index = 0; index < rows.length; index++) {
            final row = rows[index];
            final clean = <String, Object?>{};
            for (final entry in row.entries) {
              final column = _columnAliases[entry.key] ?? entry.key;
              if (!cols.contains(column)) continue;
              if (clean.containsKey(column)) {
                throw BackupImportException(
                  'الصف ${index + 1} في $table يحتوي العمود $column مرتين.',
                );
              }
              clean[column] = _valueForDatabase(
                table,
                column,
                entry.value,
                remap,
              );
            }
            // مسار شعار المؤسسة يحتاج إعادة ربط مثل صور الحسابات والأصناف.
            // إذا لم تُضمّن الصورة في النسخة نُفرغ المسار القديم بدل ترك رابطًا
            // معطّلًا على الجهاز الجديد.
            if (table == 'settings' && clean['key'] == 'logo') {
              final oldPath = clean['value'];
              clean['value'] = oldPath is String ? (remap[oldPath] ?? '') : '';
            }
            // حماية المفتاح الأجنبي: فئة/صنف يشير إلى قسم غير متوفر محلياً
            // ⇒ نُفرغ العلاقة مؤقتاً (NULL) فيُعرض تحت «عام» بدل كسر قيد
            // sections(id) وإسقاط الاستعادة بأكملها.
            if ((table == 'item_categories' || table == 'items') &&
                clean['section_id'] != null &&
                !knownSectionIds.contains(clean['section_id'])) {
              clean['section_id'] = null;
            }
            if (clean.isEmpty) {
              throw BackupImportException(
                'الصف ${index + 1} في $table لا يحتوي أعمدة مفهومة.',
              );
            }
            if (isNexora &&
                _stableIdTables.contains(table) &&
                (clean['id'] == null || !clean.containsKey('id'))) {
              throw BackupImportException(
                'الصف ${index + 1} في $table يفتقد المعرّف الثابت.',
              );
            }
            if (isNexora &&
                table == 'settings' &&
                (clean['key'] == null || !clean.containsKey('key'))) {
              throw BackupImportException(
                'الصف ${index + 1} في settings يفتقد المفتاح.',
              );
            }

            try {
              await txn.insert(
                table,
                clean,
                conflictAlgorithm: ConflictAlgorithm.abort,
              );
              // كل قسم يُستورد يصبح مرجعاً معروفاً لما بعده من الفئات.
              if (table == 'sections' && clean['id'] != null) {
                knownSectionIds.add(clean['id']);
              }
            } catch (e) {
              throw BackupImportException(
                'تعذّر استيراد الصف ${index + 1} من $table؛ أُلغيت الاستعادة بالكامل: $e',
              );
            }
            imported++;
          }
        }

        await _validateOptionalReferences(txn);
        try {
          await AppDatabase.migrateToV35(
            txn,
            workspaceId: requireWorkspaceId,
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L12713', e, stackTrace: st);
        }
        try {
          await AppDatabase.migrateToV36(
            txn,
            workspaceId: requireWorkspaceId,
          );
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L12719', e, stackTrace: st);
        }
        if (_deviceId != null && _deviceId!.isNotEmpty) {
          await txn.insert(
            'settings',
            {'key': 'sync.deviceId', 'value': _deviceId!},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          if (allowCrossFingerprint) {
            await txn.insert(
              'settings',
              {'key': 'creatorDeviceId', 'value': _deviceId!},
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
            await txn.delete(
              'sync_meta',
              where: "key = 'demotedToAgentBy'",
            );
          }
        }
        await txn.insert('activity', {
          'text': 'استيراد نسخة احتياطية ($imported سجلًا)',
          'ref_type': 'backup',
          'ref_id': '',
          'user_name': 'المدير',
          'created_at': DateTime.now().toIso8601String(),
        });
        return imported;
      });
    } catch (e) {
      await _deleteFiles(createdFiles);
      if (e is BackupImportException) rethrow;
      throw BackupImportException(
        'فشلت الاستعادة بالكامل ولم تُطبّق أي تغييرات: $e',
      );
    } finally {
      try {
        await ensureOrgLogoFileMaterialized();
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L12756', e, stackTrace: st);
      }
    }
  }

  /// بعد استعادة المدير لنسخة احتياطية: يعيد تسجيل كل البيانات المستعادة
  /// كعمليات مزامنة جديدة (upsert) فتُدفع رأساً إلى كل أجهزة المجموعة —
  /// دون هذا تبقى النسخة المستعادة حبيسة جهاز المدير.
  /// يعيد عدد السجلات التي جُدولت للمزامنة (0 خارج المجموعة).
  Future<int> resyncAllToGroup() async {
    _ensureNotVisitMode();
    final mode = await workspaceMode();
    if (mode == 'standalone') return 0;
    if (!await isWorkspaceOwner()) return 0;
    final db = await _db;
    // (جدول، كيان) بترتيب يحترم الاعتمادية عند التطبيق على الطرف الآخر.
    const tables = <(String, EntityKind)>[
      ('categories', EntityKind.category),
      ('currencies', EntityKind.currency),
      ('accounts', EntityKind.account),
      ('sections', EntityKind.section),
      ('item_categories', EntityKind.itemCategory),
      ('items', EntityKind.item),
      ('transactions', EntityKind.tx),
      ('stock_moves', EntityKind.stockMove),
      ('vouchers', EntityKind.voucher),
      ('cashboxes', EntityKind.cashbox),
      ('expense_categories', EntityKind.expenseCategory),
      ('cashbox_moves', EntityKind.cashboxMove),
      ('warehouses', EntityKind.warehouse),
      ('warehouse_stocks', EntityKind.warehouseStock),
      ('warehouse_transfers', EntityKind.warehouseTransfer),
      ('employees', EntityKind.employee),
      ('employee_ledger', EntityKind.employeeLedger),
      ('pharmacy_drugs', EntityKind.pharmacyDrug),
      ('pharmacy_batches', EntityKind.pharmacyBatch),
      ('pharmacy_invoices', EntityKind.pharmacyInvoice),
      ('pharmacy_purchases', EntityKind.pharmacyPurchase),
      ('pharmacy_shifts', EntityKind.pharmacyShift),
      ('pharmacy_movements', EntityKind.pharmacyMovement),
      ('reminders', EntityKind.reminder),
      ('users', EntityKind.user),
      ('user_permissions', EntityKind.userPermission),
      ('work_shifts', EntityKind.workShift),
    ];
    var queued = 0;
    await db.transaction((txn) async {
      final rec = await newRecorder(txn);
      for (final (table, kind) in tables) {
        String? whereClause;
        if (table == 'items') {
          whereClause = "(is_deleted IS NULL OR is_deleted = 0) AND (deleted_at IS NULL OR deleted_at = '')";
        } else if (table == 'accounts' ||
            table == 'sections' ||
            table == 'item_categories' ||
            table == 'cashboxes' ||
            table == 'expense_categories' ||
            table == 'warehouses' ||
            table == 'employees') {
          whereClause = "deleted_at IS NULL OR deleted_at = ''";
        } else if (table == 'transactions') {
          whereClause = "(deleted_at IS NULL OR deleted_at = '') AND status != 'cancelled'";
        } else if (table == 'vouchers' ||
            table == 'cashbox_moves' ||
            table == 'warehouse_transfers' ||
            table == 'employee_ledger' ||
            table.startsWith('pharmacy_')) {
          whereClause = "deleted_at IS NULL OR deleted_at = ''";
        }
        if (table.startsWith('pharmacy_')) {
          final exists = await txn.rawQuery(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1",
            [table],
          );
          if (exists.isEmpty) continue;
        }
        final rows = await txn.query(table, where: whereClause);
        for (final row in rows) {
          final payload = Map<String, Object?>.from(row);
          payload['__from_resync'] = 1;
          // سطور الفاتورة تُرحّل داخل حمولة العملية المالية نفسها.
          if (kind == EntityKind.tx) {
            payload['items'] = await _lineMaps(txn, row['id'] as int);
          } else if (kind == EntityKind.warehouseTransfer) {
            payload['items'] = await txn.query(
              'warehouse_transfer_items',
              where: 'transfer_id = ?',
              whereArgs: [row['id']],
              orderBy: 'id ASC',
            );
          } else if (kind == EntityKind.pharmacyInvoice) {
            final invWs = '${row['workspace_id'] ?? requireWorkspaceId}'.trim();
            payload['lines'] = await txn.query(
              'pharmacy_invoice_lines',
              where:
                  "workspace_id = ? AND invoice_id = ? AND COALESCE(deleted_at, '') = ''",
              whereArgs: [invWs, row['id']],
            );
          }
          final entityId = switch (kind) {
            EntityKind.currency => '${row['code']}',
            EntityKind.userPermission => '${row['user_email'] ?? row['id']}',
            _ => '${row['id']}',
          };
          await rec.record(
            entityType: kind,
            entityId: entityId,
            opType: OpKind.update, // upsert على الطرف المستقبل
            payload: payload,
          );
          queued++;
        }
      }
    });
    return queued;
  }

  /// إعادة إنشاء/تحديث ملف شعار المنشأة المحلي في المسار المعتمد تلقائياً من
  /// `org.icon.b64` (أو ترميزه إن كان ملفاً محلياً فقط) وضبط مفتاح `settings['logo']`.
  Future<String> ensureOrgLogoFileMaterialized() async {
    try {
      final st = await settings();
      final rawB64 = (st['org.icon.b64'] ?? '').trim();
      final currentLogo = (st['logo'] ?? '').trim();
      if (rawB64.isNotEmpty) {
        final compactB64 = await MediaPaths.compactOrgLogoBase64String(rawB64);
        if (compactB64.isNotEmpty && compactB64 != rawB64) {
          await setSetting('org.icon.b64', compactB64);
        }
        final relPath = await MediaPaths.materializeOrgLogoBase64(
          compactB64.isNotEmpty ? compactB64 : rawB64,
        );
        if (relPath.isNotEmpty) {
          if (relPath != currentLogo) {
            await setSetting('logo', relPath);
          }
          return relPath;
        }
      } else if (currentLogo.isNotEmpty) {
        final abs = MediaPaths.toAbsolute(currentLogo);
        final f = File(abs);
        if (f.existsSync()) {
          final bytes = await f.readAsBytes();
          if (bytes.isNotEmpty) {
            final compact = await MediaPaths.encodeCompactOrgLogoBase64(bytes);
            if (compact.isNotEmpty) {
              await setSetting('org.icon.b64', compact);
              final relPath = await MediaPaths.materializeOrgLogoBase64(compact);
              if (relPath.isNotEmpty && relPath != currentLogo) {
                await setSetting('logo', relPath);
                return relPath;
              }
            }
          }
          return currentLogo;
        } else {
          await setSetting('logo', '');
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L12892', e, stackTrace: st);
    }
    return '';
  }

  /// إعادة جدولة شعار المنشأة (`org.icon.b64` دائماً لجميع المنشآت) وصور الأصناف
  /// غير المضغوطة (حصرياً للمنشآت المفعّل فيها `allow_cloud_media_sync`).
  Future<int> backfillCloudMediaIfNeeded({bool forceItems = false}) async {
    try {
      final mode = await workspaceMode();
      if (mode == 'standalone') return 0;
      await ensureOrgLogoFileMaterialized();

      final db = await _db;
      final wsId = (_workspaceId ?? '').trim().isEmpty
          ? 'default'
          : _workspaceId!.trim();
      var count = 0;

      // 1) شعار المنشأة (org.icon.b64): يتزامن ويُستعاد لجميع المنشآت دائماً
      final rawOrgIcon = ((await getSetting('org.icon.b64')) ?? '').trim();
      if (rawOrgIcon.isNotEmpty) {
        final compactLogo =
            await MediaPaths.compactOrgLogoBase64String(rawOrgIcon);
        if (compactLogo.isNotEmpty) {
          final logoHash =
              sha256.convert(utf8.encode(compactLogo)).toString();
          final logoMetaKey = 'logo_backfilled_hash:$wsId';
          final prevRows = await db.query(
            'sync_meta',
            columns: ['value'],
            where: 'key = ?',
            whereArgs: [logoMetaKey],
            limit: 1,
          );
          final prevHash =
              prevRows.isEmpty ? '' : '${prevRows.first['value'] ?? ''}'.trim();
          if (prevHash != logoHash) {
            await setSyncedSetting('org.icon.b64', compactLogo);
            await db.insert(
              'sync_meta',
              {'key': logoMetaKey, 'value': logoHash},
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
            count++;
          }
        }
      }

      // 2) صور الأصناف: تتزامن بدون ضغط فقط للمنشآت المسموح لها بمزامنة الصور
      final allowMediaSync = SubscriptionGuard.isLocalMediaSyncAllowed(
        await getSetting('allow_cloud_media_sync'),
      );
      if (!allowMediaSync) return count;

      final syncedKey = 'media_backfilled_items_v2:$wsId';
      final syncedMap = <String, String>{};
      try {
        final prevItemRows = await db.query(
          'sync_meta',
          columns: ['value'],
          where: 'key = ?',
          whereArgs: [syncedKey],
          limit: 1,
        );
        if (prevItemRows.isNotEmpty) {
          final rawJson = '${prevItemRows.first['value'] ?? ''}'.trim();
          if (rawJson.isNotEmpty) {
            final dec = jsonDecode(rawJson);
            if (dec is Map) {
              for (final e in dec.entries) {
                syncedMap['${e.key}'] = '${e.value}';
              }
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L12967', e, stackTrace: st);
      }

      final itemRows = await db.query(
        'items',
        where:
            "COALESCE(image, '') <> '' AND COALESCE(deleted_at, '') = '' AND COALESCE(is_deleted, 0) = 0",
      );
      if (itemRows.isNotEmpty) {
        final thumbsById = <int, String>{};
        final hashesById = <int, String>{};
        for (final row in itemRows) {
          final id = (row['id'] as num?)?.toInt();
          final img = '${row['image'] ?? ''}'.trim();
          if (id == null || img.isEmpty) continue;
          final fHash = await MediaPaths.fileHash(img);
          if (fHash.isEmpty) continue;
          if (!forceItems && syncedMap['$id'] == fHash) continue;
          final b64 = await MediaPaths.encodeRawItemImageBase64(img);
          if (b64.isNotEmpty) {
            thumbsById[id] = b64;
            hashesById[id] = fHash;
          }
        }
        if (thumbsById.isNotEmpty) {
          await db.transaction((txn) async {
            final rec = await newRecorder(txn);
            for (final row in itemRows) {
              final id = (row['id'] as num?)?.toInt();
              if (id == null) continue;
              final b64 = thumbsById[id];
              if (b64 == null || b64.isEmpty) continue;
              final payload = Map<String, Object?>.from(row)
                ..['thumb_b64'] = b64
                ..['__qty_changed'] = 0
                ..['__media_backfill'] = 1;
              await rec.record(
                entityType: EntityKind.item,
                entityId: '$id',
                opType: OpKind.update,
                payload: payload,
              );
              final h = hashesById[id];
              if (h != null) syncedMap['$id'] = h;
              count++;
            }
          });
          await db.insert(
            'sync_meta',
            {'key': syncedKey, 'value': jsonEncode(syncedMap)},
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
        }
      }
      return count;
    } catch (e) {
      debugPrint('Repo.backfillCloudMediaIfNeeded error: $e');
      return 0;
    }
  }

  /// يحوّل القيم إلى أنواع تقبلها sqflite، ويعيد ربط الصور.
  Object? _valueForDatabase(
    String table,
    String column,
    Object? value,
    Map<String, String> remap,
  ) {
    if (_isImageColumn(table, column) && value is String && value.isNotEmpty) {
      // النسخة بلا صورة مضمّنة لا تترك مسار الهاتف القديم معطّلًا.
      return remap[value] ?? '';
    }
    if (value is bool) return value ? 1 : 0;
    if (value == null || value is String || value is num) return value;
    if (value is List<int>) return value;
    throw BackupImportException(
      'قيمة غير مدعومة في $table.$column؛ أُلغيت الاستعادة.',
    );
  }

  bool _isImageColumn(String table, String column) =>
      (table == 'transactions' &&
          (column == 'image' || column == 'attachment')) ||
      ((table == 'accounts' || table == 'items') && column == 'image');

  /// يتحقق من العلاقات التي لم يفرضها المخطط صراحةً.
  Future<void> _validateOptionalReferences(DatabaseExecutor db) async {
    final checks = <({String table, String column, String parent})>[
      (table: 'stock_moves', column: 'account_id', parent: 'accounts'),
      (table: 'vouchers', column: 'tx_id', parent: 'transactions'),
      (table: 'items', column: 'category_id', parent: 'item_categories'),
      (table: 'transaction_items', column: 'item_id', parent: 'items'),
    ];
    for (final check in checks) {
      final rows = await db.rawQuery('''
        SELECT COUNT(*) AS count
        FROM ${check.table} child
        WHERE child.${check.column} IS NOT NULL
          AND NOT EXISTS (
            SELECT 1 FROM ${check.parent} parent
            WHERE parent.id = child.${check.column}
          )
      ''');
      final count = (rows.first['count'] as num?)?.toInt() ?? 0;
      if (count > 0) {
        throw BackupImportException(
          'وجدت $count إحالة غير صالحة في ${check.table}.${check.column}.',
        );
      }
    }
  }

  /// أسماء أعمدة جدول، أو مجموعة فارغة إن لم يكن موجودًا.
  Future<Set<String>> _columnsOf(DatabaseExecutor db, String table) async {
    final info = await db.rawQuery('PRAGMA table_info($table)');
    return info.map((c) => c['name'] as String).toSet();
  }

  /// يكتب الصور المضمّنة إلى القرص ويعيد خريطة المسار القديم ← الجديد.
  Future<Map<String, String>> _restoreImages(
    Map<String, Object?> backup,
    List<File> createdFiles,
  ) async {
    final raw = backup['images'];
    if (raw == null) return const {};
    if (raw is! Map) {
      throw const BackupImportException('حقل images في النسخة غير صالح.');
    }
    if (raw.isEmpty) return const {};

    final out = <String, String>{};
    final dir = await getApplicationDocumentsDirectory();
    final folder = Directory('${dir.path}/images');
    await folder.create(recursive: true);
    var i = 0;

    for (final entry in raw.entries) {
      final oldPath = '${entry.key}';
      final b64 = entry.value;
      if (oldPath.isEmpty || b64 is! String || b64.isEmpty) {
        throw const BackupImportException('توجد صورة مضمّنة ناقصة أو فارغة.');
      }
      if (out.containsKey(oldPath)) {
        throw BackupImportException('مسار صورة مكرر في النسخة: $oldPath');
      }

      late final List<int> bytes;
      try {
        bytes = base64Decode(b64);
      } catch (e) {
        throw BackupImportException(
          'ترميز الصورة غير صالح للمسار $oldPath: $e',
        );
      }
      if (bytes.isEmpty || bytes.length > 10 * 1024 * 1024) {
        throw BackupImportException('حجم الصورة غير صالح للمسار: $oldPath');
      }
      final extension = _imageExtension(oldPath);
      final name =
          'restored-${DateTime.now().millisecondsSinceEpoch}-${i++}$extension';
      final file = File('${folder.path}/$name');
      createdFiles.add(file);
      try {
        await file.writeAsBytes(bytes, flush: true);
      } catch (e) {
        throw BackupImportException('تعذّر حفظ الصورة $oldPath: $e');
      }
      out[oldPath] = file.path;
    }
    return out;
  }

  String _imageExtension(String path) {
    final extension = p.extension(path).toLowerCase();
    return const {
      '.png',
      '.jpg',
      '.jpeg',
      '.webp',
      '.gif',
      '.heic',
      '.pdf',
      '.mp4',
      '.mov',
      '.doc',
      '.docx',
      '.xls',
      '.xlsx',
    }.contains(extension)
        ? extension
        : '.png';
  }

  Future<void> _deleteFiles(Iterable<File> files) async {
    for (final file in files) {
      try {
        if (await file.exists()) await file.delete();
      } catch (e, st) {
        // لا نغيّر رسالة فشل المعاملة بسبب ملف مؤقت يتعذر حذفه.
        DiagnosticLogger.instance.recordError('repo.c6', e, stackTrace: st);
      }
    }
  }

  /// يحوّل أي ملف نسخ احتياطي إلى `{جدول: [صفوف]}`.
  ///
  /// يدعم `{data:{...}}` (نكسورا)، والخريطة المسطّحة، وأسماء مرادفة مثل
  /// `customers` و`entries`. القوائم الفارغة تبقى موجودة حتى تُقبل نسخة
  /// صحيحة لا تحتوي سجلات بعد.
  Map<String, List<Map<String, Object?>>> _normalize(Map<String, Object?> b) {
    Map? src;
    final d = b['data'];
    if (d is Map) {
      src = d;
    } else if (b.values.any((v) => v is List)) {
      src = b;
    }
    if (src == null) return {};

    const alias = <String, String>{
      'accounts': 'accounts',
      'customers': 'accounts',
      'contacts': 'accounts',
      'parties': 'accounts',
      'transactions': 'transactions',
      'entries': 'transactions',
      'operations': 'transactions',
      'records': 'transactions',
      'transaction_items': 'transaction_items',
      'transactionitems': 'transaction_items',
      'tx_items': 'transaction_items',
      'txitems': 'transaction_items',
      'invoice_items': 'transaction_items',
      'invoiceitems': 'transaction_items',
      'vouchers': 'vouchers',
      'receipts': 'vouchers',
      'currencies': 'currencies',
      'categories': 'categories',
      'sections': 'sections',
      'store_sections': 'sections',
      'item_categories': 'item_categories',
      'itemcategories': 'item_categories',
      'inventory_categories': 'item_categories',
      'product_categories': 'item_categories',
      'users': 'users',
      'user_permissions': 'user_permissions',
      'userpermissions': 'user_permissions',
      'work_shifts': 'work_shifts',
      'workshifts': 'work_shifts',
      'shifts': 'work_shifts',
      'reminders': 'reminders',
      'conversations': 'conversations',
      'messages': 'messages',
      'activity': 'activity',
      'settings': 'settings',
      'items': 'items',
      'products': 'items',
      'inventory': 'items',
      'stock_moves': 'stock_moves',
      'stockmoves': 'stock_moves',
      'templates': 'templates',
    };

    final out = <String, List<Map<String, Object?>>>{};
    src.forEach((k, v) {
      final table = alias['$k'.toLowerCase()];
      if (table == null) return;
      if (v is! List) {
        throw BackupImportException('جدول $table ليس قائمة صفوف صالحة.');
      }
      final rows = <Map<String, Object?>>[];
      for (final r in v) {
        if (r is! Map) {
          throw BackupImportException(
            'يحتوي جدول $table على عنصر ليس صفًا صالحًا.',
          );
        }
        rows.add(r.map((a, b) => MapEntry('$a', b)));
      }
      out.putIfAbsent(table, () => []).addAll(rows);
    });
    return out;
  }

  // ==================== فئات الأصناف ====================

  /// فئات المخزون فقط؛ لا تختلط بتصنيفات الحسابات.
  // ══════════════════════════════════════════════════════════════════════
  // (2026-09-22) أقسام المتجر — المستوى الأول: قسم ← فئة ← صنف
  // ══════════════════════════════════════════════════════════════════════

  /// اسم القسم الافتراضي: الفئة بلا قسم تُصنَّف تحته تلقائياً في العرض.
  static const String generalSectionName = 'عام';

  Future<List<Section>> sections() async {
    final db = await _db;
    final rows = await db.query(
      'sections',
      where: "deleted_at IS NULL OR deleted_at = ''",
      orderBy: 'sort_order ASC, name COLLATE NOCASE ASC',
    );
    return rows.map(Section.fromMap).toList();
  }

  /// قسم «عام»: يُنشأ مرة واحدة ليكون ملاذ الفئات بلا قسم.
  Future<int> ensureGeneralSection() async {
    final db = await _db;
    final wsId = requireWorkspaceId;
    final existing = await db.query(
      'sections',
      where:
          "name = ? AND workspace_id = ? AND (deleted_at IS NULL OR deleted_at = '')",
      whereArgs: [generalSectionName, wsId],
      limit: 1,
    );
    if (existing.isNotEmpty) return existing.first['id'] as int;
    final nowIso = DateTime.now().toIso8601String();
    return await db.transaction((txn) async {
      final inTxn = await txn.query(
        'sections',
        where:
            "name = ? AND workspace_id = ? AND (deleted_at IS NULL OR deleted_at = '')",
        whereArgs: [generalSectionName, wsId],
        limit: 1,
      );
      if (inTxn.isNotEmpty) return inTxn.first['id'] as int;
      final id = await txn.insert('sections', {
        'id': newGlobalId(),
        'workspace_id': wsId,
        'name': generalSectionName,
        'icon': 'apps',
        'sort_order': 0,
        'deleted_at': '',
        'created_at': nowIso,
        'updated_at': nowIso,
      });
      await queueOperation(
        entityType: EntityKind.section,
        entityId: '$id',
        opType: OpKind.create,
        payload: {
          'id': id,
          'workspace_id': wsId,
          'name': generalSectionName,
          'icon': 'apps',
          'sort_order': 0,
          'deleted_at': '',
        },
        executor: txn,
      );
      return id;
    });
  }

  Future<int> saveSection(Section section) async {
    await _ensureCan(section.id == null ? 'add_tx' : 'edit_tx');
    final name = section.name.trim();
    if (name.isEmpty) throw ArgumentError('اسم القسم مطلوب');
    final db = await _db;
    // (2026-09-24) الفرادة مقيدة بمساحة العمل وبالأقسام النشطة (غير المحذوفة):
    // نفس الاسم مسموح في مساحة أخرى وممنوع تكراره بين الأقسام النشطة الحالية.
    final duplicate = await db.query(
      'sections',
      columns: ['id'],
      where:
          "name = ? COLLATE NOCASE AND id != ? AND workspace_id = ? AND (deleted_at IS NULL OR deleted_at = '')",
      whereArgs: [name, section.id ?? -1, requireWorkspaceId],
      limit: 1,
    );
    if (duplicate.isNotEmpty) throw StateError('يوجد قسم بهذا الاسم مسبقًا');

    final now = DateTime.now();
    late final int id;

    // فحص ما إذا كان هناك قسم محذوف سابقاً بنفس الاسم لإعادة استخدامه وتنشيطه
    final deletedMatch = await db.query(
      'sections',
      columns: ['id'],
      where:
          "name = ? COLLATE NOCASE AND workspace_id = ? AND deleted_at IS NOT NULL AND deleted_at != ''",
      whereArgs: [name, requireWorkspaceId],
      limit: 1,
    );

    await db.transaction((txn) async {
      if (section.id == null) {
        if (deletedMatch.isNotEmpty) {
          // إعادة تنشيط السجل المحذوف وتحديث بياناته بالكامل
          id = deletedMatch.first['id'] as int;
          await txn.update(
            'sections',
            {
              'name': name,
              'icon': section.icon,
              'icon_key': section.iconKey,
              'color_hex': section.colorHex,
              'image_path': section.imagePath,
              'sort_order': section.sortOrder,
              'deleted_at': '',
              'updated_at': now.toIso8601String(),
            },
            where: 'id = ?',
            whereArgs: [id],
          );
          // تنظيف أي سجلات محذوفة مكررة أخرى بنفس الاسم إن وُجدت
          await txn.delete(
            'sections',
            where:
                "name = ? COLLATE NOCASE AND workspace_id = ? AND id != ? AND deleted_at IS NOT NULL AND deleted_at != ''",
            whereArgs: [name, requireWorkspaceId, id],
          );
          await queueOperation(
            entityType: EntityKind.section,
            entityId: '$id',
            opType: OpKind.create,
            payload: {
              'id': id,
              'name': name,
              'icon': section.icon,
              'icon_key': section.iconKey,
              'color_hex': section.colorHex,
              'image_path': section.imagePath,
              'sort_order': section.sortOrder,
              'deleted_at': '',
            },
            executor: txn,
          );
        } else {
          id = await txn.insert('sections', {
            'id': newGlobalId(),
            // (2026-09-24) مساحة العمل تُحفظ صراحةً: بلاها يبقى الصف على
            // القيمة الافتراضية 'default' فلا يطابقه فحص الفرادة المقيد بالمساحة.
            'workspace_id': requireWorkspaceId,
            'name': name,
            'icon': section.icon,
            'icon_key': section.iconKey,
            'color_hex': section.colorHex,
            'image_path': section.imagePath,
            'sort_order': section.sortOrder,
            'deleted_at': '',
            'created_at': now.toIso8601String(),
            'updated_at': now.toIso8601String(),
          });
          await queueOperation(
            entityType: EntityKind.section,
            entityId: '$id',
            opType: OpKind.create,
            payload: {
              'id': id,
              'name': name,
              'icon': section.icon,
              'icon_key': section.iconKey,
              'color_hex': section.colorHex,
              'image_path': section.imagePath,
              'sort_order': section.sortOrder,
              'deleted_at': '',
            },
            executor: txn,
          );
        }
      } else {
        id = section.id!;
        // عند تعديل اسم قسم قائم، نحذف أي سجلات محذوفة سابقة بنفس الاسم الجديد
        if (deletedMatch.isNotEmpty) {
          await txn.delete(
            'sections',
            where:
                "name = ? COLLATE NOCASE AND workspace_id = ? AND id != ? AND deleted_at IS NOT NULL AND deleted_at != ''",
            whereArgs: [name, requireWorkspaceId, id],
          );
        }
        await txn.update(
          'sections',
          {
            'name': name,
            'icon': section.icon,
            'icon_key': section.iconKey,
            'color_hex': section.colorHex,
            'image_path': section.imagePath,
            'sort_order': section.sortOrder,
            'deleted_at': '',
            'updated_at': now.toIso8601String(),
          },
          where: 'id = ?',
          whereArgs: [id],
        );
        await queueOperation(
          entityType: EntityKind.section,
          entityId: '$id',
          opType: OpKind.update,
          payload: {
            'id': id,
            'name': name,
            'icon': section.icon,
            'icon_key': section.iconKey,
            'color_hex': section.colorHex,
            'image_path': section.imagePath,
            'sort_order': section.sortOrder,
            'deleted_at': '',
          },
          executor: txn,
        );
      }
    });
    await logActivity('حفظ قسم: $name', 'section', '$id');
    return id;
  }

  /// حذف قسم: يحذف القسم وكافة الفئات التابعة له تلقائياً (حذف تتابعي)
  /// مع فك ربط الأصناف من القسم والفئات التابعة لتبقى بيانات المنتجات محفوظة.
  Future<void> deleteSection(int id) async {
    await _ensureCan('delete_tx');
    final db = await _db;
    final now = DateTime.now().toIso8601String();

    // جلب كافة الفئات التابعة لهذا القسم لحذفها وتصعيد حركات الحذف
    final catRows = await db.query(
      'item_categories',
      where: 'section_id = ?',
      whereArgs: [id],
    );
    final catIds = catRows.map((r) => r['id'] as int).toList();

    await db.transaction((txn) async {
      // 1) فك ربط أصناف هذا القسم
      await txn.update(
        'items',
        {'section_id': null, 'updated_at': now},
        where: 'section_id = ?',
        whereArgs: [id],
      );

      // 2) فك ربط أصناف الفئات التابعة للقسم ومسح اسم الفئة
      for (final catId in catIds) {
        await txn.update(
          'items',
          {'category_id': null, 'category': '', 'updated_at': now},
          where: 'category_id = ?',
          whereArgs: [catId],
        );
      }

      // 3) حذف الفئات التابعة للقسم من جدول الفئات
      if (catIds.isNotEmpty) {
        await txn.delete(
          'item_categories',
          where: 'section_id = ?',
          whereArgs: [id],
        );
      }

      // 4) تعليم القسم كمحذوف
      await txn.update(
        'sections',
        {'deleted_at': now, 'updated_at': now},
        where: 'id = ?',
        whereArgs: [id],
      );

      // 5) تسجيل عمليات الحذف في طابور المزامنة
      final rec = await newRecorder(txn);
      for (final catId in catIds) {
        await rec.record(
          entityType: EntityKind.itemCategory,
          entityId: '$catId',
          opType: OpKind.delete_,
          payload: {'id': catId},
        );
      }
      await rec.record(
        entityType: EntityKind.section,
        entityId: '$id',
        opType: OpKind.delete_,
        payload: {'id': id},
      );
    });
    await logActivity('حذف قسم وحذف فئاته التابعة (${catIds.length} فئة)', 'section', '$id');
  }

  /// (2026-09-22) فئات الأصناف.
  /// [rootsOnly] = true  ⇒ الفئات الرئيسية فقط (parent_id IS NULL).
  /// [parentId]          ⇒ الأبناء المباشرون لفئة بعينها.
  /// كلتا الحالتين مدعومتان بفهرس idx_item_cat_parent (استعلام محلي فوري).
  Future<List<ItemCategory>> itemCategories({
    bool rootsOnly = false,
    int? parentId,
    int? sectionId,
  }) async {
    final db = await _db;
    const delClause =
        "(deleted_at IS NULL OR TRIM(deleted_at) = '' OR TRIM(deleted_at) = 'null')";
    final whereList = <String>[delClause];
    List<Object?>? args;
    if (rootsOnly && sectionId != null) {
      whereList.add('parent_id IS NULL AND (section_id = ? OR section_id IS NULL)');
      args = [sectionId];
    } else if (rootsOnly) {
      whereList.add('parent_id IS NULL');
    } else if (parentId != null) {
      whereList.add('parent_id = ?');
      args = [parentId];
    } else if (sectionId != null) {
      // قسم محدد: فئاته + الفئات بلا قسم (تظهر تحت «عام»).
      whereList.add('(section_id = ? OR section_id IS NULL)');
      args = [sectionId];
    }
    final rows = await db.query(
      'item_categories',
      where: whereList.join(' AND '),
      whereArgs: args,
      orderBy: 'name COLLATE NOCASE ASC',
    );
    return rows.map(ItemCategory.fromMap).toList();
  }

  /// (2026-09-22 / 3.98.41) الشجرة كاملة: الفئات الرئيسية وفي كل واحدة أبناؤها
  /// وأحفادها شجرياً لأي عمق — قراءة واحدة للجدول تُجمَّع في الذاكرة.
  Future<List<ItemCategory>> itemCategoryTree() async {
    final all = await itemCategories();
    final activeIds = <int>{
      for (final c in all)
        if (c.id != null) c.id!,
    };
    final roots = <ItemCategory>[];
    final byParent = <int, List<ItemCategory>>{};
    for (final c in all) {
      final p = c.parentId;
      // إذا غابت الفئة الأب أو حُذفت أو أشارت الفئة لنفسها، تُعرض كجذر آمن
      // حتى لا تختفي الفئة الفرعية والأصناف المرتبطة بها عن المستخدم.
      if (p == null || p == c.id || !activeIds.contains(p)) {
        roots.add(c);
      } else {
        byParent.putIfAbsent(p, () => <ItemCategory>[]).add(c);
      }
    }
    final visited = <int>{};
    ItemCategory attachChildren(ItemCategory node) {
      final nodeId = node.id;
      if (nodeId != null && !visited.add(nodeId)) {
        return node.withChildren(const <ItemCategory>[]);
      }
      final kids = byParent[nodeId] ?? const <ItemCategory>[];
      final resolvedKids = <ItemCategory>[];
      for (final kid in kids) {
        final kidId = kid.id;
        if (kidId != null && visited.contains(kidId)) continue;
        resolvedKids.add(attachChildren(kid));
      }
      return node.withChildren(resolvedKids);
    }

    final result = roots.map(attachChildren).toList();
    // شبكة أمان أخيرة للحلقات الدائرية المغلقة (A -> B -> A)
    for (final c in all) {
      final cid = c.id;
      if (cid != null && !visited.contains(cid)) {
        result.add(attachChildren(c));
      }
    }
    return result;
  }

  /// (3.98.41) استخراج معرّف الفئة مضافاً إليه جميع معرّفات الفئات الأبناء والأحفاد التابعة لها شجرياً لأي عمق.
  Future<Set<int>> getCategoryAndAllDescendantIds(int categoryId) async {
    final all = await itemCategories();
    return category_tree.getCategoryAndAllDescendantIds(categoryId, all);
  }

  /// إضافة فئة أو تعديل اسمها مع تحديث اسم الفئة في الأصناف التابعة لها.
  Future<int> saveItemCategory(ItemCategory category) async {
    await _ensureCan(category.id == null ? 'add_tx' : 'edit_tx');
    final name = category.name.trim();
    if (name.isEmpty) throw ArgumentError('اسم الفئة مطلوب');

    final db = await _db;
    // (3.98.39 / D4) الفرادة داخل نطاق الأب نفسه فقط: يمكن أن تحمل فئتان
    // فرعيتان تحت أبوين مختلفين الاسم ذاته («أخرى» مثلاً) بلا تعارض.
    final parentScope = category.parentId ?? 0;
    final duplicate = await db.query(
      'item_categories',
      columns: ['id'],
      where: 'name = ? COLLATE NOCASE AND id != ? AND COALESCE(parent_id, 0) = ? '
          "AND (deleted_at IS NULL OR deleted_at = '')",
      whereArgs: [name, category.id ?? -1, parentScope],
      limit: 1,
    );
    if (duplicate.isNotEmpty) {
      throw StateError(category.parentId == null
          ? 'توجد فئة رئيسية بهذا الاسم مسبقًا'
          : 'توجد فئة فرعية بهذا الاسم مسبقًا تحت نفس الفئة الأب');
    }

    // تنظيف أي فئات محذوفة سابقة بنفس الاسم داخل نفس نطاق الأب
    await db.delete(
      'item_categories',
      where: 'name = ? COLLATE NOCASE AND id != ? AND COALESCE(parent_id, 0) = ? '
          "AND deleted_at IS NOT NULL AND deleted_at != ''",
      whereArgs: [name, category.id ?? -1, parentScope],
    );

    // إذا كانت الفئة فرعية (لها parentId)، ترث تلقائياً قسم الفئة الأب أو الجد لضمان اتساق الشجرة.
    int? effectiveSectionId = category.sectionId;
    if (category.parentId != null) {
      var cursor = category.parentId;
      for (var guard = 0; guard < 64 && cursor != null; guard++) {
        final parentRows = await db.query(
          'item_categories',
          columns: ['section_id', 'parent_id'],
          where: 'id = ?',
          whereArgs: [cursor],
          limit: 1,
        );
        if (parentRows.isEmpty) break;
        final secId = parentRows.first['section_id'] as int?;
        if (secId != null) {
          effectiveSectionId = secId;
          break;
        }
        cursor = parentRows.first['parent_id'] as int?;
      }
    }

    late final int id;
    if (category.id == null) {
      final now = DateTime.now().toIso8601String();
      id = await db.insert('item_categories', {
        'id': newGlobalId(),
        'name': name,
        if (category.parentId != null) 'parent_id': category.parentId,
        if (effectiveSectionId != null) 'section_id': effectiveSectionId,
        'icon_key': category.iconKey,
        'color_hex': category.colorHex,
        'image_path': category.imagePath,
        'created_at': category.createdAt.toIso8601String(),
        'updated_at': now,
      });
      await queueOperation(
        entityType: EntityKind.itemCategory,
        entityId: '$id',
        opType: OpKind.create,
        payload: {
          'id': id,
          'name': name,
          if (category.parentId != null) 'parent_id': category.parentId,
          if (effectiveSectionId != null) 'section_id': effectiveSectionId,
          'icon_key': category.iconKey,
          'color_hex': category.colorHex,
          'image_path': category.imagePath,
          'created_at': category.createdAt.toIso8601String(),
          'updated_at': now,
        },
      );
      await logActivity('إضافة فئة أصناف: $name', 'item_category', '$id');
      return id;
    }

    id = category.id!;
    final now = DateTime.now().toIso8601String();
    final parentId = category.parentId;
    // (2026-09-22) منع الدوران في الشجرة: الفئة لا تكون أباً لنفسها،
    // ولا أباً لأحد أجدادها (مسار الأبناء حلقي ⇒ بيانات تالفة).
    if (parentId != null) {
      if (parentId == id) {
        throw StateError('لا يمكن جعل الفئة أباً لنفسها');
      }
      var cursor = parentId;
      for (var guard = 0; guard < 64; guard++) {
        final row = await db.query('item_categories',
            columns: ['parent_id'],
            where: 'id = ?',
            whereArgs: [cursor],
            limit: 1);
        if (row.isEmpty) break;
        final up = row.first['parent_id'] as int?;
        if (up == null) break;
        if (up == id) {
          throw StateError('لا يمكن جعل الفئة فرعاً لأحد فروعها');
        }
        cursor = up;
      }
    }
    // (2026-09-24) نقرأ القسم **السابق** قبل التحديث: قراءته بعد التحديث
    // تعيد القسم الجديد نفسه فلا يحدث أي نقل (خطأ مقارنة صامت).
    final prevRows = await db.query('item_categories',
        columns: ['section_id'], where: 'id = ?', whereArgs: [id], limit: 1);
    final prevSection =
        prevRows.isEmpty ? null : prevRows.first['section_id'] as int?;
    await db.transaction((txn) async {
      await txn.update(
        'item_categories',
        {
          'name': name,
          'parent_id': parentId,
          'section_id': effectiveSectionId,
          'icon_key': category.iconKey,
          'color_hex': category.colorHex,
          'image_path': category.imagePath,
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      // (2026-09-24) نقل الفئة إلى قسم جديد ⇒ أصنافها وفئاتها الفرعية تتبعها.
      await txn.update(
        'items',
        <String, Object?>{
          'category': name,
          'updated_at': now,
          if (prevSection != effectiveSectionId)
            'section_id': effectiveSectionId,
        },
        where: 'category_id = ?',
        whereArgs: [id],
      );
      final rec = await newRecorder(txn);
      await rec.record(
        entityType: EntityKind.itemCategory,
        entityId: '$id',
        opType: OpKind.update,
        payload: {
          'id': id,
          'name': name,
          'parent_id': parentId,
          'section_id': effectiveSectionId,
          'icon_key': category.iconKey,
          'color_hex': category.colorHex,
          'image_path': category.imagePath,
          'updated_at': now,
        },
      );

      // إذا تغيّر قسم الفئة، تتبعها جميع فئاتها الفرعية والأحفاد شجرياً لأي عمق وأصنافها تلقائياً.
      if (prevSection != effectiveSectionId) {
        final queue = <int>[id];
        final visited = <int>{id};
        while (queue.isNotEmpty) {
          final currentParentId = queue.removeLast();
          final childRows = await txn.query(
            'item_categories',
            where: "parent_id = ? AND (deleted_at IS NULL OR deleted_at = '')",
            whereArgs: [currentParentId],
          );
          for (final child in childRows) {
            final childId = child['id'] as int;
            if (!visited.add(childId)) continue;
            queue.add(childId);
            await txn.update(
              'item_categories',
              {
                'section_id': effectiveSectionId,
                'updated_at': now,
              },
              where: 'id = ?',
              whereArgs: [childId],
            );
            await txn.update(
              'items',
              {
                'section_id': effectiveSectionId,
                'updated_at': now,
              },
              where: 'category_id = ?',
              whereArgs: [childId],
            );
            await rec.record(
              entityType: EntityKind.itemCategory,
              entityId: '$childId',
              opType: OpKind.update,
              payload: {
                'id': childId,
                'name': child['name'],
                'parent_id': currentParentId,
                'section_id': effectiveSectionId,
                'icon_key': child['icon_key'],
                'color_hex': child['color_hex'],
                'image_path': child['image_path'],
                'updated_at': now,
              },
            );
          }
        }
      }
    });
    await logActivity('تعديل فئة أصناف: $name', 'item_category', '$id');
    return id;
  }

  /// جلب فئة واحدة بمعرّفها (رئيسية أو فرعية).
  Future<ItemCategory?> itemCategory(int id) async {
    final all = await itemCategories();
    for (final c in all) {
      if (c.id == id) return c;
    }
    return null;
  }

  /// نقل فئة رئيسية إلى قسم آخر، أو نقل فئة فرعية إلى فئة رئيسية أخرى،
  /// أو ترقية فئة فرعية إلى فئة رئيسية، أو تحويل فئة رئيسية إلى فئة فرعية.
  Future<void> moveCategory({
    required int categoryId,
    int? targetSectionId,
    int? targetParentId,
    bool clearParent = false,
    bool clearSection = false,
  }) async {
    final existing = await itemCategory(categoryId);
    if (existing == null) return;
    final int? nextParentId =
        clearParent ? null : (targetParentId ?? existing.parentId);
    int? nextSectionId =
        clearSection ? null : (targetSectionId ?? existing.sectionId);
    if (nextParentId != null) {
      final parentCat = await itemCategory(nextParentId);
      if (parentCat != null) {
        nextSectionId = parentCat.sectionId;
      }
    }
    await saveItemCategory(
      existing.copyWith(
        parentId: nextParentId,
        clearParentId: nextParentId == null,
        sectionId: nextSectionId,
        clearSectionId: nextSectionId == null,
      ),
    );
  }

  /// نقل صنف واحد أو مجموعة أصناف دفعة واحدة إلى أي قسم أو فئة رئيسية أو فئة فرعية.
  Future<int> moveItemsToHierarchy({
    required List<int> itemIds,
    int? sectionId,
    int? categoryId,
  }) async {
    _ensureNotVisitMode();
    if (itemIds.isEmpty) return 0;
    await _ensureCan('edit_tx');
    final db = await _db;
    int? effectiveSectionId = sectionId;
    String categoryName = 'عام';
    if (categoryId != null) {
      final catRows = await db.query(
        'item_categories',
        where: 'id = ?',
        whereArgs: [categoryId],
        limit: 1,
      );
      if (catRows.isNotEmpty) {
        categoryName = (catRows.first['name'] as String?) ?? 'عام';
        effectiveSectionId =
            (catRows.first['section_id'] as int?) ?? effectiveSectionId;
        var cursor = catRows.first['parent_id'] as int?;
        for (var guard = 0;
            guard < 64 && effectiveSectionId == null && cursor != null;
            guard++) {
          final pRows = await db.query(
            'item_categories',
            columns: ['section_id', 'parent_id'],
            where: 'id = ?',
            whereArgs: [cursor],
            limit: 1,
          );
          if (pRows.isEmpty) break;
          effectiveSectionId = pRows.first['section_id'] as int?;
          cursor = pRows.first['parent_id'] as int?;
        }
      }
    }

    final now = DateTime.now().toIso8601String();
    var moved = 0;
    await db.transaction((txn) async {
      final rec = await newRecorder(txn);
      for (final itemId in itemIds) {
        final rows = await txn.query(
          'items',
          where: 'id = ?',
          whereArgs: [itemId],
          limit: 1,
        );
        if (rows.isEmpty) continue;
        await txn.update(
          'items',
          {
            'section_id': effectiveSectionId,
            'category_id': categoryId,
            'category': categoryName,
            'updated_at': now,
          },
          where: 'id = ?',
          whereArgs: [itemId],
        );
        final updatedRow = Map<String, Object?>.from(rows.first)
          ..['section_id'] = effectiveSectionId
          ..['category_id'] = categoryId
          ..['category'] = categoryName
          ..['updated_at'] = now;
        await rec.record(
          entityType: EntityKind.item,
          entityId: '$itemId',
          opType: OpKind.update,
          payload: updatedRow,
        );
        moved++;
      }
    });
    if (moved > 0) {
      await logActivity(
        'نقل $moved صنف إلى $categoryName',
        'item',
        itemIds.first.toString(),
      );
    }
    return moved;
  }

  /// يحذف الفئة فقط، ويفك ربط أصنافها لتبقى بيانات الأصناف محفوظة.
  Future<void> deleteItemCategory(int id) async {
    await _ensureCan('delete_tx');
    final db = await _db;
    final rows = await db.query(
      'item_categories',
      where: 'id = ?',
      whereArgs: [id],
    );
    if (rows.isEmpty) return;
    final name = rows.first['name'] as String;
    final now = DateTime.now().toIso8601String();
    await db.transaction((txn) async {
      await txn.update(
        'items',
        {'category_id': null, 'category': '', 'updated_at': now},
        where: 'category_id = ?',
        whereArgs: [id],
      );
      // (2026-09-22) الفئات الفرعية تُرقّى إلى الجذر بدل أن يمحوها
      // قيد CASCADE — حذفُ فئة رئيسية لا يفقد فئاتها الفرعية.
      await txn.update(
        'item_categories',
        {'parent_id': null, 'updated_at': now},
        where: 'parent_id = ?',
        whereArgs: [id],
      );
      await txn.delete('item_categories', where: 'id = ?', whereArgs: [id]);
      final rec = await newRecorder(txn);
      await rec.record(
        entityType: EntityKind.itemCategory,
        entityId: '$id',
        opType: OpKind.delete_,
        payload: {'id': id},
      );
    });
    await logActivity('حذف فئة أصناف: $name', 'item_category', '$id');
  }

  // ==================== الأصناف والمخزون ====================

  Future<List<Item>> items({
    bool includeArchived = false,
    String q = '',
    bool includeDeleted = false,
  }) async {
    final db = await _db;
    await ApplyRemoteOp.healCorruptedItemCatalog(db);
    final where = <String>[];
    final args = <Object?>[];
    if (!includeArchived) where.add('i.archived = 0');
    if (!includeDeleted) {
      where.add('(i.is_deleted = 0 OR i.is_deleted IS NULL)');
      where.add(
          "(i.deleted_at IS NULL OR TRIM(i.deleted_at) = '' OR TRIM(i.deleted_at) = 'null')");
    }
    // (3.98.39 / الملاحظة 4) البحث يشمل الملاحظات مع أولوية درجتين:
    //   الدرجة 1: تطابق الاسم/الباركود/SKU/PLU/رقم الصنف (#id)/الفئة.
    //   الدرجة 2: تطابق الملاحظات فقط (تأتي بعد كل نتائج الدرجة الأولى).
    // كل كلمة مفتاحية يجب أن تتحقق (AND بين الكلمات، OR داخل الحقول).
    final primaryOrder = StringBuffer();
    if (q.trim().isNotEmpty) {
      final tokens = q
          .trim()
          .split(RegExp(r'\s+'))
          .where((w) => w.isNotEmpty)
          .toList();
      final primaryConds = <String>[];
      final primaryArgs = <Object?>[];
      final allConds = <String>[];
      final allArgs = <Object?>[];
      for (final tok in tokens) {
        final bare = tok.startsWith('#') ? tok.substring(1) : tok;
        final like = '%$tok%';
        final likeBare = '%$bare%';
        // الباركود محفوظ في sku وداخل units_json لوحدات التعبئة.
        const primary =
            '(i.name LIKE ? OR i.sku LIKE ? OR COALESCE(i.units_json, \'\') LIKE ? '
            'OR CAST(i.plu AS TEXT) LIKE ? '
            'OR CAST(i.id AS TEXT) LIKE ? '
            'OR COALESCE(c.name, i.category, \'\') LIKE ?)';
        final prim = [like, like, like, likeBare, likeBare, like];
        primaryConds.add(primary);
        primaryArgs.addAll(prim);
        allConds.add('($primary OR COALESCE(i.notes, \'\') LIKE ?)');
        allArgs.addAll(prim);
        allArgs.add(like);
      }
      where.add('(${allConds.join(' AND ')})');
      args.addAll(allArgs);
      primaryOrder
        ..write('CASE WHEN (')
        ..write(primaryConds.join(' AND '))
        ..write(') THEN 0 ELSE 1 END, ');
      // وسائط الترتيب تُضاف بعد وسائط WHERE (نفس الترتيب في الاستعلام).
      args.addAll(primaryArgs);
    }
    final itemsWs = requireWorkspaceId;
    where.insert(0, "(COALESCE(NULLIF(TRIM(i.workspace_id), ''), ?) = ? OR ? = 'default' OR COALESCE(NULLIF(TRIM(i.workspace_id), ''), 'default') = 'default')");
    args.insertAll(0, [itemsWs, itemsWs, itemsWs]);
    final whereClause = where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}';
    final sql = '''
      SELECT i.*, COALESCE(c.name, i.category, '') AS category_name
      FROM items i
      LEFT JOIN item_categories c ON i.category_id = c.id
      $whereClause
      ORDER BY ${primaryOrder}i.name COLLATE NOCASE
    ''';
    final rows = await db.rawQuery(sql, args.isEmpty ? null : args);
    return rows.map(Item.fromMap).toList();
  }

  Future<Item?> item(int id, {bool includeDeleted = false}) async {
    final db = await _db;
    final where = includeDeleted
        ? 'id = ?'
        : "id = ? AND (is_deleted = 0 OR is_deleted IS NULL) AND (deleted_at IS NULL OR TRIM(deleted_at) = '' OR TRIM(deleted_at) = 'null')";
    final r = await db.query('items', where: where, whereArgs: [id]);
    return r.isEmpty ? null : Item.fromMap(r.first);
  }

  /// (2026-09-24) هل يسمح الإعداد «السماح بالبيع عند نفاد الرصيد الدفتري»؟
  ///
  /// تُقرأ داخل منفّذ المعاملة نفسها: استعلام عبر [settings] (اتصال آخر)
  /// أثناء احتفاظ المعاملة بقفل كتابة ⇒ تجميد متبادل (deadlock) يجمّد
  /// الحركة 30 ثانية ثم يُفشل الاختبار/العملية.
  Future<bool> _allowNegativeStock(DatabaseExecutor txn) async {
    try {
      final rows = await txn.query(
        'settings',
        columns: ['key', 'value'],
        where: "key IN ('allowNegativeStock', 'templateId', 'businessActivity')",
      );
      final map = <String, String>{
        for (final row in rows)
          '${row['key'] ?? ''}': '${row['value'] ?? ''}'.trim(),
      };
      return ActivityTemplateRegistry.allowNegativeStockFromSettingsMap(map);
    } catch (_) {
      return false;
    }
  }

  /// الرقم التسلسلي التالي المتوقع للصنف الجديد (يبدأ من 1 فصاعداً ولا ينقص عند الحذف).
  Future<int> nextItemPlu() async {
    final db = await _db;
    return AppDatabase.nextPlu(db, workspaceId: _workspaceId);
  }

  Future<int> saveItem(
    Item it, {
    bool enforceMinBarcodeLength = false,
  }) async {
    _ensureNotVisitMode();
    final perms = await effectivePermissions().timeout(
      const Duration(seconds: 3),
      onTimeout: () => EffectivePermissions.none(''),
    );
    if (!perms.isActive || (!perms.isAdmin && !perms.canManageItems)) {
      throw StateError('ليس لديك صلاحية إدارة الأصناف.');
    }
    final db = await _db;
    // (سلامة المخزون) رفض القيم غير المنتهية فقط (NaN / Infinity) مع السماح
    // بالكميات السالبة (مثل -1 عند البيع المتزامن أوفلاين أو البيع على المكشوف).
    if (!it.quantity.isFinite) {
      throw StateError('كمية الصنف غير صالحة.');
    }
    // التحقق من الوحدات المتعددة، فرادة الباركود (الأساسي ووحدات التعبئة)، ومنع التكرار عبر المنشأة
    await _validateItemBarcodesAndUnits(
      ex: db,
      it: it,
      enforceMinBarcodeLength: enforceMinBarcodeLength,
    );
    // (2026-09-22) القسم: إن لم يُحدَّد للصنف صراحةً نستمدّه من فئته،
    // فتبقى الهرمية (قسم ← فئة ← صنف) متسقة بلا جهد من المستخدم.
    Item itemToSave = it;
    if (it.categoryId != null) {
      final catRows = await db.query('item_categories',
          columns: ['section_id'],
          where: 'id = ?',
          whereArgs: [it.categoryId],
          limit: 1);
      final sid = catRows.isEmpty ? null : catRows.first['section_id'] as int?;
      // (2026-09-24) الفئة هي المرجع في الهرمية (قسم ← فئة ← صنف):
      //  • بلا قسم للصنف ⇒ يستمدّه من فئته (السلوك القديم).
      //  • قسم صريح يخالف قسم فئته ⇒ يُصحَّح تلقائياً.
      if (sid != null && (it.sectionId == null || it.sectionId != sid)) {
        itemToSave = it.copyWith(sectionId: sid);
      }
    }
    final allowMediaSync = SubscriptionGuard.isLocalMediaSyncAllowed(
      await getSetting('allow_cloud_media_sync'),
    );
    // (W-1 ذرّية) الحفظ وعملية المزامنة وحركة التسوية في معاملة واحدة:
    // لا يبقى صنف محفوظ بلا عملية مزامنة (فيظل شبحاً محلياً) والعكس.
    final isCreate = itemToSave.id == null;
    // (سلسلة التدقيق) قراءة الكمية القديمة والصورة القديمة قبل التحديث لتوثيق أي تغيير
    // بحركة تسوية مخزنية أو حذف ملف الصورة القديم عند إزالتها.
    double prevQty = itemToSave.quantity;
    String prevImage = '';
    if (!isCreate) {
      final prevRow = await db.query('items',
          columns: ['quantity', 'image'],
          where: 'id = ?',
          whereArgs: [itemToSave.id],
          limit: 1);
      if (prevRow.isNotEmpty) {
        prevQty =
            ((prevRow.first['quantity'] as num?) ?? prevQty).toDouble();
        prevImage = '${prevRow.first['image'] ?? ''}'.trim();
      }
    }
    final nextImageTrimmed = itemToSave.image.trim();
    final imageCleared =
        !isCreate && prevImage.isNotEmpty && nextImageTrimmed.isEmpty;
    final imageChanged = isCreate || prevImage != nextImageTrimmed;
    // منع إعادة تشفير ورفع thumb_b64 في تعديلات الأصناف الروتينية (كمية/سعر/اسم)
    // لتفادي تضخم سجل العمليات السحابي؛ تُرفع فقط عند الإنشاء أو تغيير الصورة فعلياً.
    final thumbB64 = (allowMediaSync &&
            imageChanged &&
            nextImageTrimmed.isNotEmpty)
        ? await MediaPaths.encodeRawItemImageBase64(itemToSave.image)
        : '';
    if (isCreate && itemToSave.plu == null) {
      // (2026-09-24) رقم الترقيم السريع: يُعيَّن مرة واحدة عند الإضافة
      // من أعلى رقم موجود + 1، ثم يثبت للأبد (لا إعادة ترتيب ولا تدوير).
      itemToSave = itemToSave.copyWith(
        plu: await AppDatabase.nextPlu(db, workspaceId: _workspaceId),
      );
    }
    final activeOp = await activeShiftOperatorUser();
    late final int id;
    ({int itemId, String name, double qty, double minQty})? lowStock;
    await db.transaction((txn) async {
      final rec = await newRecorder(txn);
      String creatorName = '';
      try {
        if (activeOp != null && isCustomDeviceName(activeOp.name)) {
          creatorName = activeOp.name.trim();
        }
        if (creatorName.isEmpty) {
          final stRows = await txn.query(
            'settings',
            columns: ['key', 'value'],
            where:
                "key IN ('profile.owner_name', 'account.name', 'sync.deviceName')",
          );
          final stMap = <String, String>{
            for (final r in stRows)
              '${r['key'] ?? ''}'.trim(): '${r['value'] ?? ''}'.trim(),
          };
          for (final k in const [
            'profile.owner_name',
            'account.name',
            'sync.deviceName',
          ]) {
            final name = (stMap[k] ?? '').trim();
            if (isPlaceholderDeviceName(name)) continue;
            creatorName = name;
            break;
          }
        }
        if (creatorName.isEmpty) {
          final meRows = await txn.query(
            'users',
            columns: ['name'],
            where: "is_me = 1 AND COALESCE(deleted_at,'') = ''",
            limit: 1,
          );
          for (final r in meRows) {
            final name = '${r['name'] ?? ''}'.trim();
            if (isPlaceholderDeviceName(name)) continue;
            creatorName = name;
            break;
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L14227', e, stackTrace: st);
      }
      if (isCreate) {
        final newId = newGlobalId();
        final openingQty = StockLedgerMath.roundQty(itemToSave.quantity);
        if (openingQty != itemToSave.quantity) {
          itemToSave = itemToSave.copyWith(quantity: openingQty);
        }
        id = await txn.insert(
          'items',
          itemToSave.toMap()
            ..['id'] = newId
            ..['workspace_id'] = requireWorkspaceId,
        );
        if (itemToSave.plu != null) {
          try {
            final effectiveWs = (_workspaceId ?? '').trim().isEmpty
                ? 'default'
                : _workspaceId!.trim();
            await txn.insert(
              'sync_meta',
              {'key': 'last_plu:$effectiveWs', 'value': '${itemToSave.plu}'},
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('repo.L14250', e, stackTrace: st);
          }
        }
        // [H4] ترحيل الرصيد الافتتاحي للصنف الجديد إلى المخزن الرئيسي للمنشأة (is_default=1)
        // وليس إلى مخزن الجهاز المحلي المفضل لضمان اتساق الأرصدة عبر كل الأجهزة.
        final defWhId = await _resolveCanonicalMainWarehouseIdInTxn(txn, rec: rec);
        final nowIso = DateTime.now().toIso8601String();
        // [Phase 4] تسجيل الصنف (الأب) أولاً قبل warehouseStock وopening stockMove
        // لضمان عدم حجز العمليات التابعة في sync_quarantine عند الأجهزة المستقبلة.
        final payload = itemToSave.toMap()
          ..['id'] = id
          ..['workspace_id'] = requireWorkspaceId;
        if (thumbB64.isNotEmpty) payload['thumb_b64'] = thumbB64;
        if (creatorName.isNotEmpty) payload['created_by_name'] = creatorName;
        await rec.record(
          entityType: EntityKind.item,
          entityId: '$id',
          opType: OpKind.create,
          payload: payload,
        );

        if (defWhId != null) {
          final wsRowId = newGlobalId();
          final wsRow = <String, Object?>{
            'id': wsRowId,
            'workspace_id': requireWorkspaceId,
            'warehouse_id': defWhId,
            'item_id': id,
            'quantity': openingQty,
            'min_quantity': itemToSave.minQuantity,
            'updated_at': nowIso,
          };
          final existingWs = await txn.query(
            'warehouse_stocks',
            columns: const ['id'],
            where: 'workspace_id = ? AND warehouse_id = ? AND item_id = ?',
            whereArgs: [requireWorkspaceId, defWhId, id],
            limit: 1,
          );
          if (existingWs.isNotEmpty) {
            final wsUpdate = Map<String, Object?>.from(wsRow)..remove('id');
            await txn.update(
              'warehouse_stocks',
              wsUpdate,
              where: 'id = ?',
              whereArgs: [existingWs.first['id']],
            );
          } else {
            await txn.insert('warehouse_stocks', wsRow);
          }
          await rec.record(
            entityType: EntityKind.warehouseStock,
            entityId: '$wsRowId',
            opType: OpKind.create,
            payload: wsRow,
          );
        }

        // [Phase 2] تأسيس طبقة WAC المنفصلة وقيد الرصيد الافتتاحي `opening` غير القابل للتعديل
        final itemCur = itemToSave.currency.trim().isEmpty
            ? 'YER'
            : itemToSave.currency.trim().toUpperCase();
        final curDec = await _currencyDecimalInTxn(txn, itemCur);
        final wacState = WacState.initial(
          wacCost: itemToSave.buyPrice,
          valuationQty: openingQty > 0 ? openingQty : 0.0,
          currencyDecimals: curDec,
        );
        int? openingMoveId;
        if (openingQty.abs() > StockLedgerMath.kQtyEpsilon) {
          openingMoveId = newGlobalId();
          final openingMoveMap = StockMove(
            id: openingMoveId,
            itemId: id,
            kind: StockKind.opening,
            quantity: openingQty,
            unitPrice: wacState.wacCost,
            unitCost: wacState.wacCost,
            wacAfter: wacState.wacCost,
            qtyAfter: openingQty,
            warehouseId: defWhId,
            moveUid: 'opening_init_${requireWorkspaceId}_$id',
            notes: 'رصيد افتتاحي عند إنشاء الصنف',
            date: itemToSave.createdAt,
            createdAt: itemToSave.createdAt,
          ).toMap()
            ..['workspace_id'] = requireWorkspaceId;
          await txn.insert('stock_moves', openingMoveMap);
          final singleOpCreate = await isSingleStockMoveProtocolActive(txn);
          if (await _isV2ImmutableLedgerProtocol(txn)) {
            await rec.record(
              entityType: EntityKind.stockMove,
              entityId: '$openingMoveId',
              opType: OpKind.create,
              payload: <String, Object?>{
                ...openingMoveMap,
                'id': openingMoveId,
                if (creatorName.isNotEmpty) 'device_name': creatorName,
                if (singleOpCreate) '__ledger_protocol': kLedgerProtocolModeV2Immutable,
                if (singleOpCreate) '__single_op': 1,
                '__opening_already_applied': 1,
              },
            );
          }
        }
        await StockLedgerStore.saveItemValuation(
          txn,
          workspaceId: requireWorkspaceId,
          itemId: id,
          currency: itemCur,
          state: wacState,
          lastMoveId: openingMoveId,
          nowIso: nowIso,
        );
      } else {
        id = itemToSave.id!;
        final map = itemToSave.toMap();
        await txn.update('items', map, where: 'id = ?', whereArgs: [id]);
        final qtyChanged = (itemToSave.quantity - prevQty).abs() > 0.0001;
        final payload = buildPartialItemMetadataPayload(
          map,
          qtyChanged: qtyChanged,
          thumbB64: thumbB64,
          imageCleared: imageCleared,
          creatorName: creatorName,
        );
        if (imageChanged && thumbB64.isNotEmpty) {
          payload['image_changed'] = 1;
        }
        await rec.record(
          entityType: EntityKind.item,
          entityId: '$id',
          opType: OpKind.update,
          payload: payload,
        );
        if (qtyChanged) {
          // حركة تسوية بالكمية الناتجة (دلالة adjust = الرصيد بعد الحركة) —
          // داخل نفس المعاملة (W-1): الصنف والحركة وعملات المزامنة تنجح
          // أو تفشل معاً، فلا تنقطع سلسلة تدقيق المخزون عند التعديل
          // اليدوي من شاشة الأصناف.
          final now = DateTime.now();
          final res = await _applyStockMoveInTxn(
            txn,
            rec,
            StockMove(
              itemId: id,
              quantity: itemToSave.quantity,
              kind: StockKind.adjust,
              date: now,
              createdAt: now,
              notes: 'تسوية كمية من شاشة المخزون (كانت $prevQty)',
            ),
          );
          lowStock = res.lowStock;
        }
      }
    });
    if (imageCleared && prevImage.isNotEmpty) {
      try {
        final f = File(MediaPaths.toAbsolute(prevImage));
        if (f.existsSync()) {
          await f.delete();
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L14408', e, stackTrace: st);
      }
    }
    // تنبيه داخلي عند انخفاض المخزون عن حد التنبيه (بعد التزام العملية).
    if (lowStock != null) {
      await notify(
        title: 'مخزون منخفض: ${lowStock!.name}',
        body: 'الكمية المتبقية ${lowStock!.qty.toStringAsFixed(0)} '
            'وصلت حد التنبيه ${lowStock!.minQty.toStringAsFixed(0)}',
        kind: 'warning',
        entityType: 'item',
        entityId: '${lowStock!.itemId}',
      );
    }
    await logActivity(
        isCreate ? 'إضافة صنف: ${itemToSave.name}' : 'تعديل صنف: ${it.name}',
        'item',
        '$id');
    return id;
  }

  /// حذف ناعم للصنف (تبقى سطور الفواتير التاريخية باسم الصنف،
  /// مع أرشفة حركات المخزون النشطة وأرصدة المخازن لتفادي ظهور حركات يتيمة).
  Future<void> deleteItem(int id) async {
    await _ensureCan('delete_tx');
    final db = await _db;
    final now = DateTime.now().toIso8601String();
    final r = await db.query('items', where: 'id = ?', whereArgs: [id]);
    if (r.isEmpty) return;
    await db.transaction((txn) async {
      final actorId = await _effectiveActorUserId(executor: txn);
      final ws = requireWorkspaceId;
      final activeMoveRows = await txn.query(
        'stock_moves',
        columns: const ['id'],
        where:
            "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND item_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
        whereArgs: [ws, ws, id],
      );
      final archivedMoveIds = <int>[
        for (final mr in activeMoveRows)
          if ((mr['id'] as num?)?.toInt() != null) (mr['id'] as num).toInt(),
      ];
      final whStockRows = await txn.query(
        'warehouse_stocks',
        where:
            "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND item_id = ?",
        whereArgs: [ws, ws, id],
      );

      await txn.update(
        'items',
        {
          'deleted_at': now,
          'is_deleted': 1,
          'is_active': 0,
          'deleted_by': actorId,
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      await AppDatabase.runWithStockMoveResetAllowed(txn, () async {
        await txn.update(
          'stock_moves',
          {'deleted_at': now},
          where:
              "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND item_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
          whereArgs: [ws, ws, id],
        );
      });
      await txn.delete(
        'warehouse_stocks',
        where:
            "COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND item_id = ?",
        whereArgs: [ws, ws, id],
      );

      final updated = (await txn.query(
        'items',
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      ))
          .first;
      await (await newRecorder(txn)).record(
        entityType: EntityKind.item,
        entityId: '$id',
        opType: OpKind.delete_,
        payload: Map<String, Object?>.from(updated),
      );
      final trashPayload = <String, Object?>{
        ...r.first,
        if (archivedMoveIds.isNotEmpty)
          '__trash_stock_move_ids': archivedMoveIds,
        if (whStockRows.isNotEmpty)
          '__trash_warehouse_stocks':
              whStockRows.map((e) => Map<String, Object?>.from(e)).toList(),
      };
      await txn.insert('trash', {
        'store': 'items',
        'payload': jsonEncode(trashPayload),
        'label': 'صنف: ${r.first['name']}',
        'created_at': now,
      });
    });
    await logActivity('حذف صنف', 'item', '$id');
  }

  // ==================== معالجة تعارض الأصناف والباركود (أوفلاين) ====================

  /// جميع سجلات تعارض الأصناف المسجّلة (المعلقة والمعالجة).
  Future<List<OfflineItemConflict>> allItemConflicts() async {
    final db = await _db;
    await ApplyRemoteOp.healCorruptedItemCatalog(db);
    final rows = await db.query(
      'settings',
      where: "key LIKE 'item_conflict:%'",
    );
    if (rows.isEmpty) return const <OfflineItemConflict>[];

    final activeItemRows = await db.query(
      'items',
      columns: ['id', 'name', 'sku', 'is_deleted', 'deleted_at'],
      where:
          "(is_deleted = 0 OR is_deleted IS NULL) AND (deleted_at IS NULL OR TRIM(deleted_at) = '' OR TRIM(deleted_at) = 'null')",
    );
    final activeById = <int, Map<String, Object?>>{
      for (final r in activeItemRows)
        if ((r['id'] as num?)?.toInt() != null)
          (r['id'] as num).toInt(): r,
    };

    final out = <OfflineItemConflict>[];
    for (final r in rows) {
      final k = '${r['key'] ?? ''}'.trim();
      final v = '${r['value'] ?? ''}'.trim();
      final c = OfflineItemConflict.tryParseJson(v, fallbackKey: k);
      if (c == null ||
          isKnownAutoSplitItemId(c.item1Id) ||
          isKnownAutoSplitItemId(c.item2Id)) {
        await db.delete('settings', where: 'key = ?', whereArgs: [k]);
        await db.delete(
          'notifications',
          where: "entity_type = 'item_conflict' AND entity_id = ?",
          whereArgs: [k],
        );
        continue;
      }
      if (c.isPending &&
          (c.item1Id > 1000000000000 || c.item2Id > 1000000000000)) {
        final it1 = activeById[c.item1Id];
        final it2 = activeById[c.item2Id];
        final sku1 = '${it1?['sku'] ?? ''}'.trim().toLowerCase();
        final sku2 = '${it2?['sku'] ?? ''}'.trim().toLowerCase();
        // إذا حُذف أحد الصنفين أو تغيّر الباركود ولم يعد مشتركاً، يُمسح التعارض تلقائياً
        if (it1 == null || it2 == null || sku1.isEmpty || sku1 != sku2) {
          await db.delete('settings', where: 'key = ?', whereArgs: [k]);
          await db.delete(
            'notifications',
            where: "entity_type = 'item_conflict' AND entity_id = ?",
            whereArgs: [k],
          );
          continue;
        }
      }
      out.add(c);
    }
    out.sort(
      (a, b) => safeParseDateTime(b.createdAt)
          .compareTo(safeParseDateTime(a.createdAt)),
    );
    return out;
  }

  /// التعارضات المعلّقة التي تنتظر اتخاذ إجراء من المدير.
  Future<List<OfflineItemConflict>> pendingItemConflicts() async {
    final all = await allItemConflicts();
    return all.where((c) => c.isPending).toList();
  }

  /// جلب سجل تعارض محدد بمفتاحه.
  Future<OfflineItemConflict?> itemConflictByKey(
    String conflictKey, {
    DatabaseExecutor? executor,
  }) async {
    final ex = executor ?? await _db;
    final normKey = conflictKey.startsWith('item_conflict:')
        ? conflictKey
        : 'item_conflict:$conflictKey';
    final rows = await ex.query(
      'settings',
      where: 'key = ?',
      whereArgs: [normKey],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return OfflineItemConflict.tryParseJson(
      '${rows.first['value'] ?? ''}',
      fallbackKey: normKey,
    );
  }

  /// يتحقق من صحة وحدات التعبئة ومن عدم تكرار أي باركود (الأساسي أو باركود أي وحدة)
  /// داخل نفس الصنف أو مع أي صنف/وحدة أخرى في نفس المنشأة.
  Future<void> _validateItemBarcodesAndUnits({
    required DatabaseExecutor ex,
    required Item it,
    bool enforceMinBarcodeLength = false,
  }) async {
    final codes = <({String label, String code, bool isBase})>[];
    final sku = it.sku.trim();
    if (sku.isNotEmpty) {
      codes.add((label: 'الباركود الأساسي', code: sku, isBase: true));
    }
    final seenUnitNames = <String>{};
    for (final u in it.units) {
      final uname = u.name.trim();
      if (uname.isEmpty) {
        throw StateError('يرجى إدخال اسم كل وحدة تعبئة مضافة.');
      }
      if (!seenUnitNames.add(uname.toLowerCase())) {
        throw StateError('اسم وحدة التعبئة «$uname» مكرر داخل نفس الصنف.');
      }
      if (!u.conversionFactor.isFinite || u.conversionFactor <= 0) {
        throw StateError('معامل تحويل الوحدة «$uname» يجب أن يكون أكبر من صفر.');
      }
      if (!u.sellPrice.isFinite || u.sellPrice < 0) {
        throw StateError('سعر بيع الوحدة «$uname» غير صالح.');
      }
      final uCode = u.barcode.trim();
      if (uCode.isNotEmpty) {
        codes.add((label: 'وحدة «$uname»', code: uCode, isBase: false));
      }
    }

    // 1) منع التكرار داخل نفس الصنف (مثلاً باركود الوحدة = باركود الصنف أو وحدة أخرى)
    final seenLocal = <String, String>{};
    for (final entry in codes) {
      final norm = entry.code.toLowerCase();
      if (enforceMinBarcodeLength) {
        final numericVal = int.tryParse(entry.code);
        if (entry.code.length < 5 || (numericVal != null && numericVal < 10000)) {
          throw StateError(
            'الباركود اليدوي (${entry.label}) يجب ألا يقل عن 5 خانات (يبدأ من 10000 فما فوق).',
          );
        }
      }
      final prevLabel = seenLocal[norm];
      if (prevLabel != null) {
        throw StateError(
          'الباركود «${entry.code}» مكرر بين $prevLabel و${entry.label} داخل نفس الصنف.',
        );
      }
      seenLocal[norm] = entry.label;
    }

    if (codes.isEmpty) return;

    // 2) منع التكرار مع كافة الأصناف والوحدات النشطة في المنشأة
    final activeRows = await ex.query(
      'items',
      columns: ['id', 'name', 'sku', 'units_json'],
      where:
          "(is_deleted = 0 OR is_deleted IS NULL) AND (deleted_at IS NULL OR TRIM(deleted_at) IN ('', 'null'))",
    );
    String? existingSelfSku;
    if (it.id != null) {
      final selfRows = await ex.query(
        'items',
        columns: ['sku'],
        where: 'id = ?',
        whereArgs: [it.id],
        limit: 1,
      );
      if (selfRows.isNotEmpty) {
        existingSelfSku = '${selfRows.first['sku'] ?? ''}'.trim();
      }
    }

    for (final row in activeRows) {
      final rowId = (row['id'] as num?)?.toInt();
      if (it.id != null && rowId == it.id) continue;
      final otherName = '${row['name'] ?? ''}'.trim();
      final otherSku = '${row['sku'] ?? ''}'.trim();
      final otherUnits = ItemUnit.decodeList(row['units_json']);

      for (final entry in codes) {
        final norm = entry.code.toLowerCase();
        if (otherSku.isNotEmpty && otherSku.toLowerCase() == norm) {
          final allowLegacySharedBase = entry.isBase &&
              it.id != null &&
              existingSelfSku != null &&
              existingSelfSku == sku;
          if (!allowLegacySharedBase) {
            throw StateError(
              'الباركود «${entry.code}» مستخدم مسبقاً للصنف «$otherName». '
              'كل صنف أو وحدة تعبئة يجب أن يملك باركوداً فريداً.',
            );
          }
        }
        for (final ou in otherUnits) {
          final ob = ou.barcode.trim();
          if (ob.isNotEmpty && ob.toLowerCase() == norm) {
            throw StateError(
              'الباركود «${entry.code}» مستخدم مسبقاً لوحدة «${ou.name}» في الصنف «$otherName».',
            );
          }
        }
      }
    }
  }

  /// توليد باركود رقمي فريد غير مستخدم (6 خانات على الأقل، يبدأ من 100001).
  Future<String> generateUniqueItemBarcode() async {
    final db = await _db;
    final rows = await db.query(
      'items',
      columns: ['sku', 'units_json'],
    );
    final used = <String>{};
    var maxNum = 100000;
    void track(String raw) {
      final s = raw.trim();
      if (s.isEmpty) return;
      used.add(s.toLowerCase());
      final n = int.tryParse(s);
      if (n != null && n >= 100000 && n < 999999999 && n > maxNum) {
        maxNum = n;
      }
    }

    for (final r in rows) {
      track('${r['sku'] ?? ''}');
      for (final u in ItemUnit.decodeList(r['units_json'])) {
        track(u.barcode);
      }
    }
    var candidate = maxNum + 1;
    while (used.contains('$candidate')) {
      candidate++;
    }
    return '$candidate';
  }

  /// الخيار 1: تغيير باركود أحد الصنفين المتعارضين أو توليد باركود جديد له فوراً
  /// لإنهاء الاشتراك في الباركود ومزامنة النتيجة للجهازين.
  Future<String> resolveItemConflictChangeBarcode({
    required String conflictKey,
    int? targetItemId,
    String? newBarcode,
  }) async {
    _ensureNotVisitMode();
    await _ensureCan('edit_tx');
    final conflict = await itemConflictByKey(conflictKey);
    if (conflict == null) {
      throw StateError('سجل التعارض غير موجود.');
    }
    final itemId = targetItemId ?? conflict.item2Id;
    var cleanSku = (newBarcode ?? '').trim();
    if (cleanSku.isEmpty) {
      cleanSku = await generateUniqueItemBarcode();
    } else {
      final db = await _db;
      final dup = await db.query(
        'items',
        columns: ['id', 'name'],
        where:
            "LOWER(TRIM(sku)) = LOWER(TRIM(?)) AND id != ? AND COALESCE(is_deleted, 0) = 0 AND COALESCE(deleted_at, '') = ''",
        whereArgs: [cleanSku, itemId],
        limit: 1,
      );
      if (dup.isNotEmpty) {
        throw StateError(
          'الباركود «$cleanSku» مستخدم بالفعل للصنف «${dup.first['name']}». اختر باركوداً آخر أو اضغط توليد تلقائي.',
        );
      }
    }

    final db = await _db;
    final nowIso = DateTime.now().toIso8601String();
    final resolved = conflict.copyWith(
      status: 'resolved',
      resolution: 'barcode_changed',
      resolvedAt: nowIso,
    );

    await db.transaction((txn) async {
      await txn.update(
        'items',
        {'sku': cleanSku, 'updated_at': nowIso},
        where: 'id = ?',
        whereArgs: [itemId],
      );
      final updatedRows = await txn.query(
        'items',
        where: 'id = ?',
        whereArgs: [itemId],
        limit: 1,
      );
      await txn.insert(
        'settings',
        {'key': resolved.key, 'value': resolved.toJson()},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await txn.update(
        'notifications',
        {'seen': 1},
        where: "entity_type = 'item_conflict' AND entity_id = ?",
        whereArgs: [resolved.key],
      );
      try {
        final rec = await newRecorder(txn);
        if (updatedRows.isNotEmpty) {
          final payload = Map<String, Object?>.from(updatedRows.first)
            ..['id'] = itemId
            ..['__qty_changed'] = 0
            ..['__conflict_resolved'] = true;
          await rec.record(
            entityType: EntityKind.item,
            entityId: '$itemId',
            opType: OpKind.update,
            payload: payload,
          );
        }
        await rec.record(
          entityType: EntityKind.setting,
          entityId: resolved.key,
          opType: OpKind.settings,
          payload: {'key': resolved.key, 'value': resolved.toJson()},
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L14794', e, stackTrace: st);
      }
    });

    await logActivity(
      'معالجة تعارض باركود الصنف #$itemId إلى $cleanSku',
      'item',
      '$itemId',
    );
    return cleanSku;
  }

  /// الخيار 2: دمج الصنفين في بطاقة صنف واحدة مع جمع كميتيهما وتوحيد جميع الفواتير والحركات المخزنية.
  Future<int> resolveItemConflictMergeItems({
    required String conflictKey,
    int? keepItemId,
    int? mergeFromItemId,
  }) async {
    _ensureNotVisitMode();
    await _ensureCan('edit_tx');
    final conflict = await itemConflictByKey(conflictKey);
    if (conflict == null) {
      throw StateError('سجل التعارض غير موجود.');
    }
    final keepId = keepItemId ?? conflict.item1Id;
    final dropId = mergeFromItemId ??
        (keepId == conflict.item1Id ? conflict.item2Id : conflict.item1Id);

    final db = await _db;
    final nowIso = DateTime.now().toIso8601String();
    final dateStr = nowIso.split('T').first;
    final resolved = conflict.copyWith(
      status: 'resolved',
      resolution: 'merged',
      resolvedAt: nowIso,
    );

    await db.transaction((txn) async {
      final keepRows = await txn.query(
        'items',
        where: 'id = ?',
        whereArgs: [keepId],
        limit: 1,
      );
      final dropRows = await txn.query(
        'items',
        where: 'id = ?',
        whereArgs: [dropId],
        limit: 1,
      );
      if (keepRows.isEmpty) {
        throw StateError('الصنف الأساسي غير موجود.');
      }
      final keepQty = ((keepRows.first['quantity'] as num?) ?? 0).toDouble();
      final dropQty = dropRows.isEmpty
          ? 0.0
          : ((dropRows.first['quantity'] as num?) ?? 0).toDouble();
      final mergedQty = StockLedgerMath.roundQty(keepQty + dropQty);

      // [Phase 2] دفتر المخزون غير قابل للتعديل: تبقى حركات الصنف المدمج في سجله التاريخي
      // دون UPDATE، وتُرحَّل الفواتير المرتبطة + قيد إضافة/خصم مكمّل بالرصيد الصافي للصنف الأساسي.
      await txn.update(
        'transaction_items',
        {'item_id': keepId},
        where: 'item_id = ?',
        whereArgs: [dropId],
      );

      final defWhId = await _resolveCanonicalMainWarehouseIdInTxn(txn);
      final recForMerge = await newRecorder(txn);
      if (dropRows.isNotEmpty && dropQty.abs() > StockLedgerMath.kQtyEpsilon) {
        if (defWhId != null) {
          await _adjustWarehouseStockInTxn(
            txn,
            recForMerge,
            warehouseId: defWhId,
            itemId: keepId,
            itemName: '${keepRows.first['name'] ?? ''}',
            unit: '${keepRows.first['unit'] ?? 'حبة'}',
            delta: dropQty,
            allowNegative: true,
            emitStockSync: false,
          );
        }
        try {
          await txn.insert('stock_moves', {
            'id': newGlobalId(),
            'workspace_id': requireWorkspaceId,
            'item_id': keepId,
            'kind': dropQty > 0
                ? StockKind.purchase.code
                : StockKind.sale.code,
            'quantity': StockLedgerMath.roundQty(dropQty.abs()),
            'unit_price': 0,
            if (defWhId != null) 'warehouse_id': defWhId,
            'notes':
                'دمج رصيد الصنف المكرر (${conflict.item2Name}) في (${conflict.item1Name})',
            'date': dateStr,
            'created_at': nowIso,
          });
        } catch (e) {
          debugPrint('resolveItemConflictMergeItems insert move error: $e');
        }
      }

      await StockWriteGateway.writeItemQuantityInTxn(
        txn,
        itemId: keepId,
        quantity: mergedQty,
        updatedAt: nowIso,
        extraColumns: const {
          'is_deleted': 0,
          'is_active': 1,
          'deleted_at': '',
        },
      );

      if (dropRows.isNotEmpty) {
        await txn.update(
          'items',
          {
            'is_deleted': 1,
            'is_active': 0,
            'deleted_at': nowIso,
            'updated_at': nowIso,
          },
          where: 'id = ?',
          whereArgs: [dropId],
        );
      }

      await txn.insert(
        'settings',
        {'key': resolved.key, 'value': resolved.toJson()},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await txn.update(
        'notifications',
        {'seen': 1},
        where: "entity_type = 'item_conflict' AND entity_id = ?",
        whereArgs: [resolved.key],
      );

      try {
        final rec = await newRecorder(txn);
        final updatedKeep = await txn.query(
          'items',
          where: 'id = ?',
          whereArgs: [keepId],
          limit: 1,
        );
        if (updatedKeep.isNotEmpty) {
          final payload = Map<String, Object?>.from(updatedKeep.first)
            ..['id'] = keepId
            ..['quantity'] = mergedQty
            ..['__qty_changed'] = 1
            ..['__conflict_resolved'] = true;
          await rec.record(
            entityType: EntityKind.item,
            entityId: '$keepId',
            opType: OpKind.update,
            payload: payload,
          );
        }
        if (dropRows.isNotEmpty) {
          await rec.record(
            entityType: EntityKind.item,
            entityId: '$dropId',
            opType: OpKind.delete_,
            payload: {'id': dropId, 'deleted_at': nowIso, 'is_deleted': 1},
          );
        }
        await rec.record(
          entityType: EntityKind.setting,
          entityId: resolved.key,
          opType: OpKind.settings,
          payload: {'key': resolved.key, 'value': resolved.toJson()},
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L14972', e, stackTrace: st);
      }
    });

    await logActivity(
      'دمج الصنفين المتعارضين #$dropId في #$keepId',
      'item',
      '$keepId',
    );
    return keepId;
  }

  /// الخيار 3: اعتماد الفصل وإبقاء الصنفين منفصلين (مع إظهار نافذة اختيار فورية في POS عند قراءة باركود مشترك).
  Future<void> resolveItemConflictKeepSeparate({
    required String conflictKey,
  }) async {
    _ensureNotVisitMode();
    await _ensureCan('edit_tx');
    final conflict = await itemConflictByKey(conflictKey);
    if (conflict == null) {
      throw StateError('سجل التعارض غير موجود.');
    }
    final db = await _db;
    final nowIso = DateTime.now().toIso8601String();
    final resolved = conflict.copyWith(
      status: 'resolved',
      resolution: 'keep_separate',
      resolvedAt: nowIso,
    );

    await db.transaction((txn) async {
      await txn.insert(
        'settings',
        {'key': resolved.key, 'value': resolved.toJson()},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await txn.update(
        'notifications',
        {'seen': 1},
        where: "entity_type = 'item_conflict' AND entity_id = ?",
        whereArgs: [resolved.key],
      );
      try {
        final rec = await newRecorder(txn);
        await rec.record(
          entityType: EntityKind.setting,
          entityId: resolved.key,
          opType: OpKind.settings,
          payload: {'key': resolved.key, 'value': resolved.toJson()},
        );
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L15021', e, stackTrace: st);
      }
    });

    await logActivity(
      'اعتماد فصل الصنفين المتعارضين #${conflict.item1Id} و #${conflict.item2Id}',
      'item',
      '${conflict.item1Id}',
    );
  }

  Future<List<StockMove>> stockMoves({
    int? itemId,
    int limit = 200,
    bool includeDeleted = false,
    bool includeOpening = false,
  }) async {
    final db = await _db;
    final whereParts = <String>[];
    final args = <Object?>[];
    if (!includeDeleted) {
      whereParts.add("(deleted_at IS NULL OR deleted_at = '')");
    }
    if (!includeOpening) {
      whereParts.add("kind != '${StockKind.opening.code}'");
    }
    if (itemId != null) {
      whereParts.add('item_id = ?');
      args.add(itemId);
    }
    final rows = await db.query(
      'stock_moves',
      where: whereParts.isEmpty ? null : whereParts.join(' AND '),
      whereArgs: args.isEmpty ? null : args,
      orderBy: 'date DESC, id DESC',
      limit: limit,
    );
    return rows.map(StockMove.fromMap).toList();
  }

  /// سجل حركات الصنف كاملاً (للعرض في صفحة «تتبع حركات الصنف»):
  /// يبدأ من الكمية الافتتاحية عند إنشاء الصنف (من قيود `opening` الصريحة أو `create` التاريخية)،
  /// ثم يطوي كل حركة زمنياً من الأقدم إلى الأحدث (شاملاً قيود العكس `reversal`) بدقة تقريب صارمة.
  Future<List<StockHistoryEntry>> stockMoveHistory(int itemId) async {
    final db = await _db;
    final moves = await db.query(
      'stock_moves',
      where: "item_id = ? AND (deleted_at IS NULL OR deleted_at = '')",
      whereArgs: [itemId],
      orderBy: 'date ASC, created_at ASC, id ASC',
    );
    final parsedMoves = moves.map(StockMove.fromMap).toList();
    final explicitOpenings =
        parsedMoves.where((m) => m.kind == StockKind.opening).toList();

    // 1. الكمية الافتتاحية عند إنشاء الصنف (من قيود opening الصريحة أولاً بدون ازدواجية).
    double? openingQtyResolved;
    DateTime openingDate = DateTime.fromMillisecondsSinceEpoch(0);
    if (explicitOpenings.isNotEmpty) {
      openingQtyResolved = explicitOpenings.fold<double>(
        0.0,
        (sum, m) => StockLedgerMath.roundQty(sum + m.quantity),
      );
      openingDate = explicitOpenings.first.date;
    } else {
      try {
        final itemOps = await db.query(
          'operations',
          columns: ['op_type', 'payload', 'timestamp'],
          where: "entity_type = 'item' AND entity_id = ?",
          whereArgs: ['$itemId'],
          orderBy: 'version ASC, timestamp ASC',
        );
        for (final row in itemOps) {
          final opType = '${row['op_type'] ?? ''}';
          final raw = '${row['payload'] ?? ''}';
          if (raw.isEmpty) continue;
          try {
            final decoded = jsonDecode(raw);
            if (decoded is Map && decoded['quantity'] is num) {
              final q = (decoded['quantity'] as num).toDouble();
              if (opType == 'create') {
                openingQtyResolved = StockLedgerMath.roundQty(q);
                final ts = safeParseNullableDateTime('${row['timestamp'] ?? ''}');
                if (ts != null) openingDate = ts;
                break;
              } else if (openingQtyResolved == null &&
                  (decoded['__from_stock_move'] != null ||
                      decoded['__from_stock_move_delete'] != null) &&
                  decoded['__stock_move_delta'] is num) {
                openingQtyResolved = StockLedgerMath.roundQty(
                  q - (decoded['__stock_move_delta'] as num).toDouble(),
                );
              }
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('repo.L15115', e, stackTrace: st);
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L15117', e, stackTrace: st);
      }
    }

    if (openingQtyResolved == null ||
        openingDate.millisecondsSinceEpoch < 1) {
      try {
        final itemRows = await db.query(
          'items',
          columns: ['quantity', 'created_at'],
          where: 'id = ?',
          whereArgs: [itemId],
          limit: 1,
        );
        if (itemRows.isNotEmpty) {
          final itemRow = itemRows.first;
          if (openingDate.millisecondsSinceEpoch < 1) {
            final createdDt =
                safeParseNullableDateTime('${itemRow['created_at'] ?? ''}');
            if (createdDt != null) openingDate = createdDt;
          }
          if (openingQtyResolved == null) {
            final currentItemQty =
                (itemRow['quantity'] as num?)?.toDouble() ?? 0.0;
            final hasAdjust =
                moves.any((m) => '${m['kind'] ?? ''}'.trim() == 'adjust');
            if (moves.isEmpty) {
              openingQtyResolved = StockLedgerMath.roundQty(currentItemQty);
            } else if (!hasAdjust) {
              var nonAdjustSum = 0.0;
              for (final m in parsedMoves) {
                nonAdjustSum =
                    StockLedgerMath.roundQty(nonAdjustSum + m.kind.qtySign * m.quantity);
              }
              openingQtyResolved =
                  StockLedgerMath.roundQty(currentItemQty - nonAdjustSum);
            }
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L15155', e, stackTrace: st);
      }
    }
    final double openingQty = StockLedgerMath.roundQty(openingQtyResolved ?? 0.0);

    final deviceByMove = <String, Map<String, String>>{};
    final moveIds =
        moves.map((m) => '${m['id'] ?? ''}').where((v) => v.isNotEmpty).toSet();
    if (moveIds.isNotEmpty) {
      final placeholders = moveIds.map((_) => '?').join(',');
      try {
        final opRows = await db.rawQuery(
          "SELECT entity_id, device_id, payload FROM operations "
          "WHERE entity_type = 'stockMove' AND entity_id IN ($placeholders)",
          moveIds.toList(),
        );
        for (final r in opRows) {
          final eid = '${r['entity_id'] ?? ''}';
          final devId = '${r['device_id'] ?? ''}';
          String devName = '';
          try {
            final raw = '${r['payload'] ?? ''}';
            if (raw.isNotEmpty) {
              final dec = jsonDecode(raw);
              if (dec is Map) {
                for (final k in const ['device_name', 'created_by_name', 'user_name']) {
                  final v = '${dec[k] ?? ''}'.trim();
                  if (v.isNotEmpty && !isPlaceholderDeviceName(v)) {
                    devName = v;
                    break;
                  }
                }
              }
            }
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('repo.L15188', e, stackTrace: st);
          }
          deviceByMove[eid] = {'device_id': devId, 'device_name': devName};
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L15191', e, stackTrace: st);
      }
    }

    final deviceNameById = <String, String>{};
    final devIds = deviceByMove.values
        .map((v) => v['device_id'] ?? '')
        .where((v) => v.isNotEmpty)
        .toSet();
    if (devIds.isNotEmpty) {
      final placeholders = devIds.map((_) => '?').join(',');
      try {
        final devRows = await db.rawQuery(
          "SELECT id, name FROM devices WHERE id IN ($placeholders)",
          devIds.toList(),
        );
        for (final r in devRows) {
          deviceNameById['${r['id'] ?? ''}'] = '${r['name'] ?? ''}';
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L15209', e, stackTrace: st);
      }
    }

    final accountNameById = <int, String>{};
    final accountIds = moves
        .map((r) => (r['account_id'] as num?)?.toInt())
        .whereType<int>()
        .where((id) => id > 0)
        .toSet();
    if (accountIds.isNotEmpty) {
      final placeholders = accountIds.map((_) => '?').join(',');
      try {
        final accRows = await db.rawQuery(
          "SELECT id, name FROM accounts WHERE id IN ($placeholders) AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
          [...accountIds, requireWorkspaceId, requireWorkspaceId],
        );
        for (final r in accRows) {
          final id = (r['id'] as num?)?.toInt();
          if (id != null) {
            accountNameById[id] = '${r['name'] ?? ''}'.trim();
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L15231', e, stackTrace: st);
      }
    }

    final warehouseNameById = <int, String>{};
    final warehouseIds = moves
        .map((r) => (r['warehouse_id'] as num?)?.toInt())
        .whereType<int>()
        .where((id) => id > 0)
        .toSet();
    if (warehouseIds.isNotEmpty) {
      final placeholders = warehouseIds.map((_) => '?').join(',');
      try {
        final whRows = await db.rawQuery(
          "SELECT id, name FROM warehouses WHERE id IN ($placeholders) AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
          [...warehouseIds, requireWorkspaceId, requireWorkspaceId],
        );
        for (final r in whRows) {
          final id = (r['id'] as num?)?.toInt();
          if (id != null) {
            warehouseNameById[id] = '${r['name'] ?? ''}'.trim();
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L15253', e, stackTrace: st);
      }
    }

    final docNumberRe = RegExp(r'#([^\s\[\]،,]+)');

    // 4. طيّ الحركات من الأقدم إلى الأحدث مع احتساب الرصيد التراكمي بدقة صارمة.
    final result = <StockHistoryEntry>[];

    result.add(StockHistoryEntry(
      kind: StockKind.adjust,
      quantity: openingQty,
      date: openingDate,
      runningQty: openingQty,
      isOpening: true,
    ));

    var running = openingQty;
    for (final m in parsedMoves) {
      if (m.kind == StockKind.opening) {
        continue; // الرصيد الافتتاحي الصريح مُمثَّل بالفعل في السطر الافتتاحي الأول
      }
      final delta = m.kind == StockKind.adjust
          ? StockLedgerMath.roundQty(m.quantity - running)
          : StockLedgerMath.roundQty(m.kind.qtySign * m.quantity);
      running = StockLedgerMath.roundQty(running + delta);
      final entry = deviceByMove['${m.id ?? ''}'];
      String deviceName = entry?['device_name'] ?? '';
      final devId = entry?['device_id'] ?? '';
      if (deviceName.isEmpty && devId.isNotEmpty) {
        deviceName = deviceNameById[devId] ?? devId;
        if (isPlaceholderDeviceName(deviceName)) {
          deviceName = devId;
        }
      }
      final accName = m.accountId != null
          ? (accountNameById[m.accountId!] ?? '')
          : '';
      final whName = m.warehouseId != null
          ? (warehouseNameById[m.warehouseId!] ?? '')
          : '';
      final docMatch = docNumberRe.firstMatch(m.notes);
      final docNum = docMatch != null ? '#${docMatch.group(1)}' : '';
      result.add(StockHistoryEntry(
        kind: m.kind,
        quantity: m.quantity,
        unitPrice: m.unitPrice,
        notes: m.notes,
        date: m.date,
        deviceName: deviceName,
        runningQty: running,
        accountId: m.accountId,
        accountName: accName,
        warehouseId: m.warehouseId,
        warehouseName: whName,
        docNumber: docNum,
        delta: delta,
      ));
    }
    return result;
  }

  /// قراءة عدد المنازل العشرية للعملة من قاعدة البيانات داخل معاملة.
  Future<int> _currencyDecimalInTxn(DatabaseExecutor ex, String code) async {
    final clean = code.trim().toUpperCase();
    try {
      final rows = await ex.query(
        'currencies',
        columns: const ['decimal'],
        where: 'code = ? AND workspace_id = ?',
        whereArgs: [clean, requireWorkspaceId],
        limit: 1,
      );
      if (rows.isNotEmpty) {
        return (rows.first['decimal'] as num?)?.toInt() ?? 2;
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L15328', e, stackTrace: st);
    }
    for (final c in kDefaultCurrencies) {
      if (c.code.toUpperCase() == clean) return c.decimal;
    }
    return 2;
  }

  /// هل فعّلت هذه المنشأة بروتوكول الدفتر غير القابل للتعديل (`v2_immutable`)
  /// عبر علم المنشأة `workspaces/$ws/meta/ledger_protocol`؟
  /// الافتراضي `false` (`legacy_compatible`) للحفاظ على التوافق الكامل مع `almohaseb-v2`.
  /// [Phase 3] هل وضع العملية الواحدة (`stockMove` فقط) مُفعّل فعلياً لهذه المنشأة؟
  /// يشترط معاً:
  /// 1) علم المنشأة `ledger_protocol == 'v2_immutable'`.
  /// 2) جميع الأجهزة النشطة غير المطرودة على إصدار `>= 3.99.11`.
  Future<bool> isSingleStockMoveProtocolActive(DatabaseExecutor ex) async {
    if (!await _isV2ImmutableLedgerProtocol(ex)) return false;
    return allActiveDevicesSupportSingleStockMove(ex, requireWorkspaceId);
  }

  Future<bool> _isV2ImmutableLedgerProtocol(DatabaseExecutor ex) async {
    try {
      final mode = await resolveWorkspaceLedgerProtocolMode(ex, requireWorkspaceId);
      return mode == kLedgerProtocolModeV2Immutable;
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L15351', e, stackTrace: st);
    }
    return false;
  }

  /// ينفّذ حركة مخزون واحدة داخل معاملة قاعدة بيانات نشطة [txn]،
  /// ويرمي [StateError] عند تجاوز الرصيد المتاح لإجبار المعاملة على التراجع (Rollback).
  Future<({int id, ({int itemId, String name, double qty, double minQty})? lowStock})>
      _applyStockMoveInTxn(
    Transaction txn,
    SyncRecorder rec,
    StockMove m, {
    bool? allowNegativeOverride,
    double? effectiveUnitCostOverride,
    bool updateWacValuation = true,
  }) async {
    final effectiveWhId = await _normalizeWarehouseIdForWriteInTxn(
      txn,
      m.warehouseId,
      rec: rec,
    );
    final singleOpMode = await isSingleStockMoveProtocolActive(txn);
    final preMoveUid = m.moveUid.trim();
    if (preMoveUid.isNotEmpty) {
      final dupRows = await txn.query(
        'stock_moves',
        columns: const ['id'],
        where: 'workspace_id = ? AND move_uid = ?',
        whereArgs: [requireWorkspaceId, preMoveUid],
        limit: 1,
      );
      if (dupRows.isNotEmpty) {
        return (id: (dupRows.first['id'] as num).toInt(), lowStock: null);
      }
    }
    final moveId = m.id ?? newGlobalId();
    final safeQty = StockLedgerMath.roundQty(m.quantity);
    final r = await txn.query(
      'items',
      where: 'id = ?',
      whereArgs: [m.itemId],
      limit: 1,
    );
    ({int itemId, String name, double qty, double minQty})? lowStock;
    final moveMap = StockMove(
      id: moveId,
      itemId: m.itemId,
      kind: m.kind,
      quantity: safeQty,
      unitPrice: m.unitPrice,
      accountId: m.accountId,
      warehouseId: effectiveWhId,
      reversesMoveId: m.reversesMoveId,
      unitCost: m.unitCost,
      wacAfter: m.wacAfter,
      qtyAfter: m.qtyAfter,
      moveUid: m.moveUid,
      notes: m.notes,
      date: m.date,
      createdAt: m.createdAt,
    ).toMap();

    if (r.isNotEmpty) {
      final it = Item.fromMap(r.first);
      final allowNegative =
          allowNegativeOverride ?? await _allowNegativeStock(txn);
      final double resultingQty;
      if (effectiveWhId != null) {
        final isExplicitWarehouseAdjust =
            m.kind == StockKind.adjust && m.warehouseId != null;
        final double whDelta;
        final bool setExactWh;
        final double? exactWhQty;
        if (m.kind == StockKind.adjust) {
          if (isExplicitWarehouseAdjust) {
            setExactWh = true;
            exactWhQty = safeQty;
            whDelta = 0.0;
          } else {
            final sumRows = await txn.rawQuery('''
              SELECT COALESCE(SUM(ws.quantity), 0) AS total_qty, COUNT(ws.id) AS cnt
              FROM warehouse_stocks ws
              INNER JOIN warehouses w ON w.id = ws.warehouse_id
              WHERE ws.item_id = ?
                AND ws.workspace_id = ?
                AND w.workspace_id = ?
                AND COALESCE(TRIM(w.deleted_at),'') = ''
            ''', [m.itemId, requireWorkspaceId, requireWorkspaceId]);
            final whCount = (sumRows.firstOrNull?['cnt'] as num?)?.toInt() ?? 0;
            if (whCount <= 1) {
              setExactWh = true;
              exactWhQty = safeQty;
              whDelta = 0.0;
            } else {
              throw StateError(
                'لا يمكن تنفيذ جرد مطلق للصنف «${it.name}» بدون تحديد المخزن لأنه موزع على أكثر من مخزن ($whCount مخازن).',
              );
            }
          }
        } else {
          setExactWh = false;
          exactWhQty = null;
          whDelta = StockLedgerMath.roundQty(m.kind.qtySign * safeQty);
        }
        resultingQty = StockLedgerMath.roundQty(await _adjustWarehouseStockInTxn(
          txn,
          rec,
          warehouseId: effectiveWhId,
          itemId: m.itemId,
          itemName: it.name,
          unit: it.unit,
          setExact: setExactWh,
          exactQuantity: exactWhQty,
          delta: whDelta,
          allowNegative: allowNegative,
          emitStockSync: !singleOpMode,
          fromStockMoveId: m.kind != StockKind.adjust ? moveId : null,
        ));
      } else {
        final rawDelta = m.kind == StockKind.adjust
            ? safeQty - it.quantity
            : m.kind.qtySign * safeQty;
        resultingQty = StockLedgerMath.roundQty(it.quantity + rawDelta);
        if (!allowNegative && Fmt.moneyGt(0, resultingQty)) {
          throw StateError(
            m.kind == StockKind.sale
                ? 'الكمية المطلوبة من «${it.name}» غير متوفرة. '
                    'المتاح: ${it.quantity.toStringAsFixed(0)} ${it.unit}.'
                : 'لا يمكن أن يصير رصيد «${it.name}» سالباً '
                    '(الناتج ${resultingQty.toStringAsFixed(0)} ${it.unit}). '
                    'فعّل «السماح بالبيع عند نفاد الرصيد» من الإعدادات.',
          );
        }
      }

      final now = DateTime.now().toIso8601String();
      final itemCur =
          it.currency.trim().isEmpty ? 'YER' : it.currency.trim().toUpperCase();
      final curDec = await _currencyDecimalInTxn(txn, itemCur);
      final curWac = await StockLedgerStore.loadItemValuation(
        txn,
        workspaceId: requireWorkspaceId,
        itemId: m.itemId,
        fallbackBuyPrice: it.buyPrice,
        fallbackQty: it.quantity,
        currencyDecimals: curDec,
      );
      final effectiveCost = StockLedgerMath.roundCost(
        effectiveUnitCostOverride ??
            (m.unitCost > 0
                ? m.unitCost
                : (m.unitPrice > 0 ? m.unitPrice : curWac.wacCost)),
        currencyDecimals: curDec,
      );
      late final WacState nextWac;
      switch (m.kind) {
        case StockKind.opening:
          nextWac = curWac.applyOpening(
            qty: safeQty,
            unitCost: effectiveCost,
            currencyDecimals: curDec,
          );
          break;
        case StockKind.purchase:
          nextWac = updateWacValuation
              ? curWac.applyPurchase(
                  qty: safeQty,
                  unitCost: effectiveCost,
                  currencyDecimals: curDec,
                )
              : curWac.applySaleReturn(qty: safeQty);
          break;
        case StockKind.purchaseReturn:
          nextWac = updateWacValuation
              ? curWac.applyPurchaseReturn(
                  qty: safeQty,
                  unitCost: effectiveCost > 0 ? effectiveCost : curWac.wacCost,
                  currencyDecimals: curDec,
                )
              : curWac.applySale(qty: safeQty);
          break;
        case StockKind.sale:
          nextWac = curWac.applySale(qty: safeQty);
          break;
        case StockKind.ret:
          nextWac = curWac.applySaleReturn(qty: safeQty);
          break;
        case StockKind.adjust:
          nextWac = curWac.applyAdjust(newTotalQty: resultingQty);
          break;
        case StockKind.reversal:
          nextWac = curWac;
          break;
      }

      final recordedUnitCost = (m.kind == StockKind.sale || m.kind == StockKind.ret)
          ? curWac.wacCost
          : (effectiveCost > 0 ? effectiveCost : curWac.wacCost);
      moveMap['id'] = moveId;
      moveMap['workspace_id'] = requireWorkspaceId;
      moveMap['warehouse_id'] = effectiveWhId;
      moveMap['unit_cost'] = recordedUnitCost;
      moveMap['wac_after'] = nextWac.wacCost;
      moveMap['qty_after'] = resultingQty;

      final gwRes = await StockWriteGateway.recordMoveAndRecomputeInTxn(
        txn,
        moveMap: moveMap,
        nextWarehouseQty: null,
        nextItemTotalQty: resultingQty,
        nowIso: now,
      );
      moveMap['move_uid'] = gwRes.moveUid;
      final resolvedMoveId = gwRes.moveId ?? moveId;
      if (gwRes.deduplicated) {
        return (id: resolvedMoveId, lowStock: null);
      }
      await StockLedgerStore.saveItemValuation(
        txn,
        workspaceId: requireWorkspaceId,
        itemId: m.itemId,
        currency: itemCur,
        state: nextWac,
        lastMoveId: resolvedMoveId,
        nowIso: now,
      );

      final delta = StockLedgerMath.roundQty(resultingQty - it.quantity);
      String moveDevName = kDefaultMemberName;
      try {
        final devNameRows = await txn.query(
          'settings',
          columns: ['value'],
          where: "key = 'sync.deviceName'",
          limit: 1,
        );
        if (devNameRows.isNotEmpty) {
          final v = '${devNameRows.first['value'] ?? ''}'.trim();
          if (v.isNotEmpty) moveDevName = v;
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L15569', e, stackTrace: st);
      }
      final movePayload = Map<String, Object?>.from(moveMap)
        ..['id'] = moveId
        ..['device_name'] = moveDevName;
      if (singleOpMode) {
        movePayload['__ledger_protocol'] = kLedgerProtocolModeV2Immutable;
        movePayload['__single_op'] = 1;
      }
      await rec.record(
        entityType: EntityKind.stockMove,
        entityId: '$moveId',
        opType: OpKind.create,
        payload: movePayload,
      );
      // [Phase 3] في وضع العملية الواحدة (`v2_immutable` + كل الأجهزة >= 3.99.11)،
      // نكتفي بعملية `stockMove` واحدة غير قابلة للتعديل بدلاً من إرسال لقطة الصنف المكررة.
      if (!singleOpMode) {
        final updatedItemRows = await txn.query(
          'items',
          where: 'id = ?',
          whereArgs: [m.itemId],
          limit: 1,
        );
        final itemPayload = updatedItemRows.isNotEmpty
            ? Map<String, Object?>.from(updatedItemRows.first)
            : <String, Object?>{
                ...it.toMap(),
                'id': m.itemId,
              };
        itemPayload['id'] = m.itemId;
        itemPayload['quantity'] = resultingQty;
        itemPayload['updated_at'] = now;
        itemPayload['__from_stock_move'] = moveId;
        itemPayload['__stock_move_delta'] = delta;
        await rec.record(
          entityType: EntityKind.item,
          entityId: '${m.itemId}',
          opType: OpKind.update,
          payload: itemPayload,
        );
      }
      await logActivityTx(
        txn,
        '${m.kind.label}: ${it.name} × $safeQty',
        'stock',
        '$moveId',
      );
      if (!it.excludeFromShortages &&
          it.minQuantity > 0 &&
          resultingQty <= it.minQuantity) {
        lowStock = (
          itemId: m.itemId,
          name: it.name,
          qty: resultingQty,
          minQty: it.minQuantity,
        );
      }
    } else {
      moveMap['id'] = moveId;
      moveMap['workspace_id'] = requireWorkspaceId;
      moveMap['warehouse_id'] = effectiveWhId;
      final gwRes = await StockWriteGateway.insertStockMoveIdempotent(
        txn,
        moveMap: moveMap,
      );
      moveMap['move_uid'] = gwRes.moveUid;
    }
    return (id: moveId, lowStock: lowStock);
  }

  /// يسجّل حركة مخزنية ويحدّث كمية الصنف تلقائيًا.
  Future<int> addStockMove(StockMove m) async {
    if (m.kind == StockKind.adjust) {
      await _ensureCan('manage_warehouses');
    } else {
      await _ensureCan('add_tx');
    }
    final db = await _db;
    late final int id;
    ({int itemId, String name, double qty, double minQty})? lowStock;
    await db.transaction((txn) async {
      final rec = await newRecorder(txn);
      final res = await _applyStockMoveInTxn(txn, rec, m);
      id = res.id;
      lowStock = res.lowStock;
    });
    if (lowStock != null) {
      await notify(
        title: 'مخزون منخفض: ${lowStock!.name}',
        body: 'الكمية المتبقية ${lowStock!.qty.toStringAsFixed(0)} '
            'وصلت حد التنبيه ${lowStock!.minQty.toStringAsFixed(0)}',
        kind: 'warning',
        entityType: 'item',
        entityId: '${lowStock!.itemId}',
      );
    }
    return id;
  }

  /// (PR-2 + Phase 2) عكس صف حركة مخزون داخل معاملة نشطة عبر قيد `reversal`
  /// غير قابل للتعديل مرتبط بـ `reverses_move_id` — بدون أي `DELETE` أو `UPDATE` على `stock_moves`.
  Future<void> _deleteStockMoveRowInTxn(
    Transaction txn,
    SyncRecorder rec,
    Map<String, Object?> moveRow,
  ) async {
    final id = moveRow['id'];
    final origIdInt = id is int ? id : int.tryParse('$id');
    if ('${moveRow['deleted_at'] ?? ''}'.trim().isNotEmpty) return;
    if (origIdInt != null &&
        (await StockLedgerStore.findActiveReversalFor(txn, origIdInt)) != null) {
      return;
    }

    final m = StockMove.fromMap(moveRow);
    final itRow = await txn.query(
      'items',
      where: 'id = ?',
      whereArgs: [m.itemId],
      limit: 1,
    );
    final nowDt = DateTime.now();
    final now = nowDt.toIso8601String();
    final effectiveWhId =
        await _normalizeWarehouseIdForWriteInTxn(txn, m.warehouseId);
    final signedDelta = m.kind == StockKind.reversal
        ? StockLedgerMath.roundQty(-m.quantity)
        : (m.kind == StockKind.adjust
            ? 0.0
            : StockLedgerMath.roundQty(-(m.kind.qtySign * m.quantity)));

    double? newQtyAfter;
    var wacAfterCost = m.wacAfter;
    if (itRow.isNotEmpty && m.kind != StockKind.adjust) {
      final it = Item.fromMap(itRow.first);
      final int? moveDelId = origIdInt ?? m.id;
      final newQty = StockLedgerMath.roundQty(
        effectiveWhId != null
            ? await _adjustWarehouseStockInTxn(
                txn,
                rec,
                warehouseId: effectiveWhId,
                itemId: m.itemId,
                itemName: it.name,
                unit: it.unit,
                delta: signedDelta,
                allowNegative: true,
                fromStockMoveDeleteId: moveDelId,
              )
            : (it.quantity + signedDelta),
      );
      newQtyAfter = newQty;
      await StockWriteGateway.writeItemQuantityInTxn(
        txn,
        itemId: m.itemId,
        quantity: newQty,
        updatedAt: now,
      );

      final itemCur =
          it.currency.trim().isEmpty ? 'YER' : it.currency.trim().toUpperCase();
      final curDec = await _currencyDecimalInTxn(txn, itemCur);
      final curWac = await StockLedgerStore.loadItemValuation(
        txn,
        workspaceId: requireWorkspaceId,
        itemId: m.itemId,
        fallbackBuyPrice: it.buyPrice,
        fallbackQty: it.quantity,
        currencyDecimals: curDec,
      );
      wacAfterCost = curWac.wacCost;
      if (m.kind == StockKind.sale) {
        final nextWac = curWac.applySaleReturn(qty: m.quantity);
        wacAfterCost = nextWac.wacCost;
        await StockLedgerStore.saveItemValuation(
          txn,
          workspaceId: requireWorkspaceId,
          itemId: m.itemId,
          currency: itemCur,
          state: nextWac,
          nowIso: now,
        );
      } else if (m.kind == StockKind.ret) {
        final nextWac = curWac.applySale(qty: m.quantity);
        wacAfterCost = nextWac.wacCost;
        await StockLedgerStore.saveItemValuation(
          txn,
          workspaceId: requireWorkspaceId,
          itemId: m.itemId,
          currency: itemCur,
          state: nextWac,
          nowIso: now,
        );
      }

      final updatedItemRows = await txn.query(
        'items',
        where: 'id = ?',
        whereArgs: [m.itemId],
        limit: 1,
      );
      final itemPayload = updatedItemRows.isNotEmpty
          ? Map<String, Object?>.from(updatedItemRows.first)
          : <String, Object?>{
              ...itRow.first,
              'id': m.itemId,
            };
      itemPayload['id'] = m.itemId;
      itemPayload['quantity'] = newQty;
      itemPayload['updated_at'] = now;
      itemPayload['__from_stock_move_delete'] = id;
      itemPayload['__stock_move_delta'] = signedDelta;
      await rec.record(
        entityType: EntityKind.item,
        entityId: '${m.itemId}',
        opType: OpKind.update,
        payload: itemPayload,
      );
    }

    final reversalId = newGlobalId();
    final reversalMove = StockMove(
      id: reversalId,
      itemId: m.itemId,
      kind: StockKind.reversal,
      quantity: signedDelta,
      unitPrice: m.unitPrice,
      unitCost: m.unitCost > 0 ? m.unitCost : wacAfterCost,
      wacAfter: wacAfterCost,
      qtyAfter: newQtyAfter,
      reversesMoveId: origIdInt,
      accountId: m.accountId,
      warehouseId: effectiveWhId,
      notes: m.notes.trim().isNotEmpty
          ? 'عكس حركة #${id ?? ''} (${m.notes.trim()})'
          : 'عكس حركة #${id ?? ''}',
      date: nowDt,
      createdAt: nowDt,
    );
    final reversalMap = reversalMove.toMap()
      ..['id'] = reversalId
      ..['workspace_id'] = requireWorkspaceId;
    if (effectiveWhId != null) {
      reversalMap['warehouse_id'] = effectiveWhId;
    }
    await txn.insert('stock_moves', reversalMap);

    if (m.kind == StockKind.purchase ||
        m.kind == StockKind.purchaseReturn ||
        m.kind == StockKind.opening) {
      await _recalculateWacForItemsInTxn(
        txn,
        rec,
        [m.itemId],
        now: now,
      );
    }

    if (await _isV2ImmutableLedgerProtocol(txn)) {
      await rec.record(
        entityType: EntityKind.stockMove,
        entityId: '$reversalId',
        opType: OpKind.create,
        payload: Map<String, Object?>.from(reversalMap)..['id'] = reversalId,
      );
    } else {
      await rec.record(
        entityType: EntityKind.stockMove,
        entityId: '$id',
        opType: OpKind.delete_,
        payload: {...moveRow, 'id': id},
      );
    }
  }

  Future<void> deleteStockMove(int id) async {
    await _ensureCan('delete_tx');
    final db = await _db;
    await db.transaction((txn) async {
      final r = await txn.query(
        'stock_moves',
        where: 'id = ?',
        whereArgs: [id],
      );
      if (r.isEmpty) return;
      // [M5] منع حذف حركة تعديل جرد مباشرةً حفاظاً على الأثر المحاسبي؛ يُلزم تسجيل جرد تصحيحي جديد.
      if ('${r.first['kind'] ?? ''}'.trim() == StockKind.adjust.code) {
        throw StateError(
          'لا يمكن حذف حركة تعديل جرد مباشرةً حفاظاً على الأثر المحاسبي. '
          'يرجى تسجيل حركة جرد تصحيحية جديدة بدلاً من الحذف.',
        );
      }
      final rec = await newRecorder(txn);
      await _deleteStockMoveRowInTxn(txn, rec, r.first);
    });
  }

  /// (المرحلة 1 — الخطوة أ: معاينة فقط بلا أي كتابة) إرجاع جدول فروقات أرصدة
  /// المخزون المقترحة لعرضه على المدير قبل الاعتماد والتطبيق.
  Future<List<InventoryReconcilePreviewItem>>
      previewInventoryReconciliation() async {
    await _ensureCan('manage_backup');
    final db = await _db;
    return ApplyRemoteOp.previewInventoryReconciliation(db);
  }

  /// (المرحلة 1 — الخطوة ب: اعتماد وتطبيق للمدير فقط) إعادة مطابقة أرصدة المخزون
  /// من السجل التاريخي مع:
  /// - منع أي جهاز عضو من بث مصالحة جماعية (`__reconciled`) إلى السحابة.
  /// - عدم تنفيذ أي تعديل إلا عند [managerApproved] == true (القيمة الافتراضية `false`).
  /// - أخذ لقطة أمان مسبقة (`Safety_Snapshot_Before_Restore`) عند تفعيل [createSafetySnapshot]
  ///   أو عبر [onBeforeApply] قبل بدء معاملة الكتابة.
  Future<int> reconcileInventory({
    bool pushToCloud = true,
    bool managerApproved = false,
    bool createSafetySnapshot = false,
    Future<void> Function()? onBeforeApply,
    Set<int>? selectedItemIds,
  }) async {
    await _ensureCan('manage_backup');
    if (pushToCloud) {
      final isOwner = await isWorkspaceOwner();
      if (!isOwner) {
        throw StateError(
          'بث إعادة مطابقة المخزون الجماعية إلى السحابة محصور بحساب المالك/المدير فقط.',
        );
      }
    }
    if (!managerApproved) {
      return 0;
    }
    if (selectedItemIds != null && selectedItemIds.isEmpty) {
      return 0;
    }

    final db = await _db;
    final preview = await ApplyRemoteOp.previewInventoryReconciliation(db);
    final targetedPreview = selectedItemIds == null
        ? preview
        : preview.where((p) => selectedItemIds.contains(p.itemId)).toList();
    if (targetedPreview.isEmpty) return 0;

    // أخذ لقطة الأمان خارج معاملة SQLite لتجنب حجز قفل قاعدة البيانات أثناء الضغط والتصدير.
    if (onBeforeApply != null) {
      await onBeforeApply();
    } else if (createSafetySnapshot) {
      await BackupEngine.createSafetySnapshotBeforeRestore(this);
    }

    final changes = <Map<String, Object?>>[];
    var fixed = 0;
    await db.transaction((txn) async {
      fixed = await ApplyRemoteOp.reconcileInventoryQuantities(
        txn,
        managerApproved: true,
        allowedItemIds: selectedItemIds,
        onChanged: (itemId, prevQty, newQty) =>
            changes.add({'id': itemId, 'prev': prevQty, 'new': newQty}),
      );
      if (pushToCloud && changes.isNotEmpty) {
        final rec = await newRecorder(txn);
        for (final c in changes) {
          final row = await txn.query(
            'items',
            where: 'id = ?',
            whereArgs: [c['id']],
            limit: 1,
          );
          if (row.isEmpty) continue;
          final payload = Map<String, Object?>.from(row.first);
          payload['id'] = c['id'];
          payload['quantity'] = c['new'];
          // (PR-2) الكمية هي جوهر التصحيح: تُطبَّق كما هي على كل جهاز (بعد فحص المالك والحداثة)،
          // والوسم التشخيصي يميز عمليات الصيانة في سجل العمليات.
          payload['__qty_changed'] = 1;
          payload['__reconciled'] = true;
          await rec.record(
            entityType: EntityKind.item,
            entityId: '${c['id']}',
            opType: OpKind.update,
            payload: payload,
          );
        }
      }
    });
    return fixed;
  }

  /// (Fix 4 — للمالك فقط) اعتماد أرصدة المخزون الحالية (`items.quantity`) كخط أساس موثّق
  /// في دفتر الأستاذ دون تعديل عمود `items.quantity` نهائياً:
  /// - يتحقق من صلاحية `manage_backup` وملكية المنشأة.
  /// - يأخذ لقطة أمان صامتة (`Safety_Snapshot_Before_Restore`) خارج معاملة SQLite.
  /// - يسجّل قيد `adjust` مرجعي لكل صنف لديه فرق في `previewInventoryReconciliation`
  ///   بتاريخ لاحق لكل الحركات والفواتير القائمة، مع معالجة آمنة للمخازن المتعددة بلا مضاعفة.
  /// - لا يلمس `items.quantity` مطلقاً ويحفظ قيمة التقييم عبر طبقة WAC.
  Future<int> baselineCurrentInventoryAsTruth({
    bool createSafetySnapshot = true,
    Future<void> Function()? onBeforeApply,
  }) async {
    await _ensureCan('manage_backup');
    if (!await isWorkspaceOwner()) {
      throw StateError(
        'اعتماد المخزون الحالي كخط أساس متاح لحساب المالك/المدير فقط.',
      );
    }
    final db = await _db;
    final preview = await ApplyRemoteOp.previewInventoryReconciliation(db);
    final health = await InventoryLedgerService.inspectDetailedHealth(
      db,
      workspaceId: requireWorkspaceId,
    );
    final targetItemIds = <int>[];
    final seenIds = <int>{};
    for (final p in preview) {
      if (p.itemId > 0 && seenIds.add(p.itemId)) {
        targetItemIds.add(p.itemId);
      }
    }
    for (final pair in [
      ...health.ledgerVsBalancedMismatchPairs,
      ...health.criticalWarehouseVsItemPairs,
    ]) {
      if (pair.itemId > 0 && seenIds.add(pair.itemId)) {
        targetItemIds.add(pair.itemId);
      }
    }
    if (targetItemIds.isEmpty) return 0;

    // أخذ لقطة الأمان خارج معاملة SQLite لتجنب حجز قفل قاعدة البيانات.
    if (onBeforeApply != null) {
      await onBeforeApply();
    } else if (createSafetySnapshot) {
      await BackupEngine.createSafetySnapshotBeforeRestore(this);
    }

    var baselined = 0;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    const noteText = 'اعتماد المخزون الحالي كخط أساس موثّق';

    await db.transaction((txn) async {
      for (final targetItemId in targetItemIds) {
        final itemRows = await txn.query(
          'items',
          columns: const ['id', 'workspace_id', 'quantity', 'buy_price', 'currency'],
          where: 'id = ?',
          whereArgs: [targetItemId],
          limit: 1,
        );
        if (itemRows.isEmpty) continue;
        final itemRow = itemRows.first;
        final itemId = (itemRow['id'] as num).toInt();
        final rawWs = '${itemRow['workspace_id'] ?? ''}'.trim();
        final effectiveWs = rawWs.isEmpty ? requireWorkspaceId : rawWs;
        final currentQty = StockLedgerMath.roundQty(
          (itemRow['quantity'] as num?)?.toDouble() ?? 0.0,
        );
        final buyPrice = ((itemRow['buy_price'] as num?) ?? 0.0).toDouble();
        final itemCur = '${itemRow['currency'] ?? ''}'.trim().isEmpty
            ? 'YER'
            : '${itemRow['currency']}'.trim().toUpperCase();
        final curDec = await _currencyDecimalInTxn(txn, itemCur);

        // حساب طابع زمني يسبق إليه كل قيد أو فاتورة سابقة لهذا الصنف ليبقى خط الأساس أخيراً.
        var maxMs = nowMs;
        final mvDates = await txn.query(
          'stock_moves',
          columns: const ['date', 'created_at'],
          where: "item_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
          whereArgs: [itemId],
        );
        for (final r in mvDates) {
          final d1 = safeParseNullableDateTime('${r['date'] ?? ''}');
          final d2 = safeParseNullableDateTime('${r['created_at'] ?? ''}');
          if (d1 != null && d1.millisecondsSinceEpoch > maxMs) {
            maxMs = d1.millisecondsSinceEpoch;
          }
          if (d2 != null && d2.millisecondsSinceEpoch > maxMs) {
            maxMs = d2.millisecondsSinceEpoch;
          }
        }
        final txDates = await txn.rawQuery('''
          SELECT t.date AS tx_date, t.created_at AS tx_created_at
          FROM transaction_items ti
          JOIN transactions t ON t.id = ti.tx_id
          WHERE ti.item_id = ?
            AND (t.workspace_id = ? OR t.workspace_id IS NULL OR t.workspace_id = '')
            AND (t.deleted_at IS NULL OR t.deleted_at = '')
            AND COALESCE(t.status, 'done') != 'cancelled'
        ''', [itemId, effectiveWs]);
        for (final r in txDates) {
          final d1 = safeParseNullableDateTime('${r['tx_date'] ?? ''}');
          final d2 = safeParseNullableDateTime('${r['tx_created_at'] ?? ''}');
          if (d1 != null && d1.millisecondsSinceEpoch > maxMs) {
            maxMs = d1.millisecondsSinceEpoch;
          }
          if (d2 != null && d2.millisecondsSinceEpoch > maxMs) {
            maxMs = d2.millisecondsSinceEpoch;
          }
        }

        final baselineMs = maxMs + 1000;
        final baselineIso =
            DateTime.fromMillisecondsSinceEpoch(baselineMs).toIso8601String();

        final rawWhStockRows = await txn.rawQuery('''
          SELECT ws.id, ws.warehouse_id, ws.quantity, ws.updated_at,
                 COALESCE(w.is_default, 0) AS is_default
          FROM warehouse_stocks ws
          INNER JOIN warehouses w ON w.id = ws.warehouse_id
          WHERE ws.item_id = ?
            AND ws.workspace_id = ?
            AND w.workspace_id = ?
            AND COALESCE(TRIM(w.deleted_at), '') = ''
        ''', [itemId, effectiveWs, effectiveWs]);
        final whDedup = WarehouseStockDedupResult.deduplicate(rawWhStockRows);
        final whStockRows = whDedup.rows;

        final curWac = await StockLedgerStore.loadItemValuation(
          txn,
          workspaceId: effectiveWs,
          itemId: itemId,
          fallbackBuyPrice: buyPrice,
          fallbackQty: currentQty,
          currencyDecimals: curDec,
        );
        final nextWac = curWac.applyAdjust(newTotalQty: currentQty);

        int? lastInsertedMoveId;
        if (whStockRows.length > 1) {
          // مخازن متعددة: نُحافظ على توزيع المخازن بلا مضاعفة ونعدّل أول/افتراضي مخزن فقط
          // إذا اختلف المجموع عن `items.quantity` الحالية (دون لمس `items.quantity` أبداً).
          final targets = <({Object? rowId, int? whId, double qty})>[];
          var existingSum = 0.0;
          for (final wr in whStockRows) {
            final q = StockLedgerMath.roundQty(
              (wr['quantity'] as num?)?.toDouble() ?? 0.0,
            );
            existingSum = StockLedgerMath.roundQty(existingSum + q);
            targets.add((
              rowId: wr['id'],
              whId: (wr['warehouse_id'] as num?)?.toInt(),
              qty: q,
            ));
          }
          final diff = StockLedgerMath.roundQty(currentQty - existingSum);
          if (diff.abs() > 0.0001) {
            final primaryIdx = whStockRows.indexWhere(
              (wr) => ((wr['is_default'] as num?)?.toInt() ?? 0) == 1,
            );
            final fixIdx = primaryIdx >= 0 ? primaryIdx : 0;
            final oldT = targets[fixIdx];
            final adjustedWhQty = StockLedgerMath.roundQty(oldT.qty + diff);
            targets[fixIdx] = (
              rowId: oldT.rowId,
              whId: oldT.whId,
              qty: adjustedWhQty,
            );
            if (oldT.rowId != null) {
              await StockWriteGateway.writeWarehouseStockQuantityInTxn(
                txn,
                rowId: oldT.rowId!,
                quantity: adjustedWhQty,
                updatedAt: baselineIso,
              );
            }
          }
          for (final t in targets) {
            final uidSuffix = t.whId != null ? 'wh${t.whId}' : 'nowh';
            final moveId = newGlobalId();
            final moveMap = <String, Object?>{
              'id': moveId,
              'workspace_id': effectiveWs,
              'item_id': itemId,
              'kind': StockKind.adjust.code,
              'quantity': t.qty,
              'unit_price': 0.0,
              'warehouse_id': t.whId,
              'unit_cost': nextWac.wacCost,
              'wac_after': nextWac.wacCost,
              'qty_after': t.qty,
              'move_uid': 'baseline_${effectiveWs}_${itemId}_${uidSuffix}_$baselineMs',
              'notes': noteText,
              'date': baselineIso,
              'created_at': baselineIso,
            };
            lastInsertedMoveId = await txn.insert('stock_moves', moveMap);
            if (hasDeviceId) {
              await queueOperation(
                entityType: EntityKind.stockMove,
                entityId: '$moveId',
                opType: OpKind.create,
                payload: {...moveMap, '__from_baseline': 1},
                executor: txn,
              );
            }
          }
        } else {
          int? singleWhId = whStockRows.length == 1
              ? (whStockRows.first['warehouse_id'] as num?)?.toInt()
              : null;
          if (whStockRows.length == 1) {
            final curSingleQty = StockLedgerMath.roundQty(
              (whStockRows.first['quantity'] as num?)?.toDouble() ?? 0.0,
            );
            final singleRowId = whStockRows.first['id'];
            if ((curSingleQty - currentQty).abs() > 0.0001 &&
                singleRowId != null) {
              await StockWriteGateway.writeWarehouseStockQuantityInTxn(
                txn,
                rowId: singleRowId,
                quantity: currentQty,
                updatedAt: baselineIso,
              );
              if (hasDeviceId) {
                await queueOperation(
                  entityType: EntityKind.warehouseStock,
                  entityId: '$singleRowId',
                  opType: OpKind.update,
                  payload: {
                    ...whStockRows.first,
                    'quantity': currentQty,
                    'updated_at': baselineIso,
                    '__from_baseline': 1,
                  },
                  executor: txn,
                );
              }
            }
          } else if (whStockRows.isEmpty) {
            final nonDelWhs = await txn.query(
              'warehouses',
              columns: const ['id'],
              where: "workspace_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
              whereArgs: [effectiveWs],
            );
            if (nonDelWhs.length == 1) {
              singleWhId = (nonDelWhs.first['id'] as num).toInt();
            } else {
              singleWhId = await _resolveCanonicalMainWarehouseIdInTxn(txn);
            }
            if (singleWhId != null) {
              final wsIdRow = newGlobalId();
              final wsInsertMap = <String, Object?>{
                'id': wsIdRow,
                'workspace_id': effectiveWs,
                'warehouse_id': singleWhId,
                'item_id': itemId,
                'quantity': currentQty,
                'min_quantity': 0.0,
                'updated_at': baselineIso,
              };
              await txn.insert('warehouse_stocks', wsInsertMap);
              if (hasDeviceId) {
                await queueOperation(
                  entityType: EntityKind.warehouseStock,
                  entityId: '$wsIdRow',
                  opType: OpKind.create,
                  payload: {...wsInsertMap, '__from_baseline': 1},
                  executor: txn,
                );
              }
            }
          }
          final moveId = newGlobalId();
          final moveMap = <String, Object?>{
            'id': moveId,
            'workspace_id': effectiveWs,
            'item_id': itemId,
            'kind': StockKind.adjust.code,
            'quantity': currentQty,
            'unit_price': 0.0,
            'warehouse_id': singleWhId,
            'unit_cost': nextWac.wacCost,
            'wac_after': nextWac.wacCost,
            'qty_after': currentQty,
            'move_uid': 'baseline_${effectiveWs}_${itemId}_$baselineMs',
            'notes': noteText,
            'date': baselineIso,
            'created_at': baselineIso,
          };
          lastInsertedMoveId = await txn.insert('stock_moves', moveMap);
          if (hasDeviceId) {
            await queueOperation(
              entityType: EntityKind.stockMove,
              entityId: '$moveId',
              opType: OpKind.create,
              payload: {...moveMap, '__from_baseline': 1},
              executor: txn,
            );
          }
        }

        await StockLedgerStore.saveItemValuation(
          txn,
          workspaceId: effectiveWs,
          itemId: itemId,
          currency: itemCur,
          state: nextWac,
          lastMoveId: lastInsertedMoveId,
          nowIso: baselineIso,
        );
        baselined++;
      }
    });
    return baselined;
  }

  /// استعلام قراءة فقط لحركات صنف محدد داخل لوحة فحص صحة البيانات.
  Future<List<Map<String, Object?>>> stockMovesForHealthAudit(
    int itemId,
  ) async {
    final db = await _db;
    final ws = requireWorkspaceId;
    return db.query(
      'stock_moves',
      columns: const [
        'id',
        'warehouse_id',
        'kind',
        'quantity',
        'notes',
        'date',
        'created_at',
      ],
      where:
          "workspace_id = ? AND item_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
      whereArgs: [ws, itemId],
      orderBy: 'date DESC, created_at DESC, id DESC',
      limit: 100,
    );
  }

  /// حذف ناعم/أرشفة الحركات اليتيمة لأصناف محذوفة أو مفقودة — متاح للمالك فقط.
  /// يأخذ لقطة أمان مسبقة ويسجّل `deleted_at` فقط دون تعديل أي رصيد صنف/مخزن،
  /// ويرفع عمليات المزامنة مع `__no_stock_delta: 1` و`__from_repair: 1`.
  Future<int> softDeleteOrphanStockMoves(
    List<int> orphanItemIds, {
    bool createSafetySnapshot = true,
  }) async {
    _ensureNotVisitMode();
    if (!await isWorkspaceOwner()) {
      throw StateError(
        'حذف الحركات اليتيمة متاح لحساب المالك/المدير فقط.',
      );
    }
    final uniqueIds = orphanItemIds.toSet().toList(growable: false);
    if (uniqueIds.isEmpty) return 0;

    if (createSafetySnapshot) {
      await BackupEngine.createSafetySnapshotBeforeRestore(this);
    }

    final db = await _db;
    final ws = requireWorkspaceId;
    final nowIso = DateTime.now().toIso8601String();
    var archived = 0;

    await db.transaction((txn) async {
      await AppDatabase.runWithStockMoveResetAllowed(txn, () async {
        for (final itemId in uniqueIds) {
          // تأكيد صارم أن الصنف محذوف أو غير موجود فعلياً قبل أرشفة حركاته
          final activeItem = await txn.query(
            'items',
            columns: const ['id'],
            where:
                "id = ? AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? "
                "AND (is_deleted = 0 OR is_deleted IS NULL) "
                "AND (deleted_at IS NULL OR TRIM(deleted_at) = '' OR LOWER(TRIM(deleted_at)) = 'null')",
            whereArgs: [itemId, ws, ws],
            limit: 1,
          );
          if (activeItem.isNotEmpty) continue;

          final moves = await txn.query(
            'stock_moves',
            columns: const ['id', 'warehouse_id', 'item_id'],
            where:
                "workspace_id = ? AND item_id = ? AND COALESCE(TRIM(deleted_at), '') = ''",
            whereArgs: [ws, itemId],
          );
          for (final m in moves) {
            final moveId = (m['id'] as num).toInt();
            await txn.update(
              'stock_moves',
              {'deleted_at': nowIso},
              where: 'id = ? AND workspace_id = ?',
              whereArgs: [moveId, ws],
            );
            if (hasDeviceId) {
              await queueOperation(
                entityType: EntityKind.stockMove,
                entityId: '$moveId',
                opType: OpKind.delete_,
                payload: {
                  'id': moveId,
                  'workspace_id': ws,
                  'item_id': itemId,
                  'warehouse_id': m['warehouse_id'],
                  'deleted_at': nowIso,
                  '__no_stock_delta': 1,
                  '__from_repair': 1,
                },
                executor: txn,
              );
            }
            archived++;
          }
          // حذف صفوف warehouse_stocks اليتيمة لنفس الصنف المحذوف/المفقود المؤكد
          // (الجدول لا يضم deleted_at — يتم الحذف بعد لقطة الأمان وضمن نفس المعاملة).
          final whOrphans = await txn.query(
            'warehouse_stocks',
            columns: const ['id', 'warehouse_id', 'item_id'],
            where: 'workspace_id = ? AND item_id = ?',
            whereArgs: [ws, itemId],
          );
          for (final wsRow in whOrphans) {
            final wsRowId = wsRow['id'];
            await txn.delete(
              'warehouse_stocks',
              where: 'id = ? AND workspace_id = ?',
              whereArgs: [wsRowId, ws],
            );
            if (hasDeviceId) {
              await queueOperation(
                entityType: EntityKind.warehouseStock,
                entityId: '$wsRowId',
                opType: OpKind.delete_,
                payload: {
                  'id': wsRowId,
                  'workspace_id': ws,
                  'item_id': itemId,
                  'warehouse_id': wsRow['warehouse_id'],
                  '__no_stock_delta': 1,
                  '__from_repair': 1,
                },
                executor: txn,
              );
            }
            archived++;
          }
        }
      });
    });
    return archived;
  }

  /// ملخّص المخزون: التكلفة والقيمة والربح المحقق والمتوقع (محوّل للعملة الافتراضية).
  Future<Map<String, double>> inventorySummary() async {
    final all = await items();
    final db = await _db;
    final curRates = await _loadCurrencyRatesInEx(db);
    var defCode = 'YER';
    try {
      final st = await db.query(
        'settings',
        columns: const ['value'],
        where: "key = 'defaultCurrency'",
        limit: 1,
      );
      if (st.isNotEmpty) {
        final v = '${st.first['value'] ?? ''}'.trim();
        if (v.isNotEmpty) defCode = v.toUpperCase();
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L15966', e, stackTrace: st);
    }

    double toDef(double v, String fromCur, [double txRate = 1.0]) =>
        CurrencyMath.convertWithBaseRate(
          v,
          fromCurrency: fromCur,
          toCurrency: defCode,
          baseRates: curRates,
          fromBaseRateOverride: txRate,
        );

    var cost = 0.0, value = 0.0, expected = 0.0, low = 0.0;
    for (final i in all) {
      cost += toDef(i.stockCost, i.currency);
      value += toDef(i.stockValue, i.currency);
      expected += toDef(i.expectedProfit, i.currency);
      if (i.low || i.out) low++;
    }

    // [WAC-H3.2] احتساب الربح المحقق من التكلفة التاريخية في transaction_items مع الخصومات والمرتجعات
    final txRows = await db.query(
      'transactions',
      columns: const [
        'id',
        'type',
        'doc_kind',
        'amount',
        'currency',
        'rate',
        'description',
        'category',
        'notes',
        'original_tx_id',
      ],
      where:
          "(deleted_at IS NULL OR deleted_at = '') AND status != 'cancelled' AND workspace_id = ?",
      whereArgs: [requireWorkspaceId],
    );
    var realised = 0.0, sales = 0.0;
    if (txRows.isNotEmpty) {
      final txById = <int, Map<String, Object?>>{};
      final ids = <int>[];
      for (final r in txRows) {
        final id = (r['id'] as num?)?.toInt();
        final dk = '${r['doc_kind'] ?? ''}'.trim();
        if (id == null ||
            dk == 'purchase' ||
            dk == 'purchase_payment' ||
            dk == 'sale_payment' ||
            dk == 'purchase_return') {
          continue;
        }
        final tp = '${r['type'] ?? ''}';
        final desc = '${r['description'] ?? ''}'.trim();
        final cat = '${r['category'] ?? ''}'.trim();
        final orig = '${r['original_tx_id'] ?? ''}'.trim();
        final notes = '${r['notes'] ?? ''}';
        final isRet = dk == 'sale_return' ||
            desc.startsWith('مرتجع ') ||
            cat == 'مرتجع مبيعات' ||
            orig.isNotEmpty ||
            notes.contains('[ORIG_TX:');
        final isSale = !isRet && (tp == OpType.revenue.code || tp == OpType.debit.code);
        if (!isSale && !isRet) continue;
        txById[id] = {...r, '_isRet': isRet};
        ids.add(id);
      }
      if (ids.isNotEmpty) {
        final linesByTx = <int, List<Map<String, Object?>>>{};
        final itemMeta = <int, Map<String, Object?>>{};
        final itemRows = await db.query(
          'items',
          columns: const ['id', 'buy_price', 'currency'],
        );
        for (final ir in itemRows) {
          final iid = (ir['id'] as num?)?.toInt();
          if (iid != null) itemMeta[iid] = ir;
        }
        for (var i = 0; i < ids.length; i += 200) {
          final end = (i + 200 < ids.length) ? i + 200 : ids.length;
          final chunk = ids.sublist(i, end);
          final ph = List.filled(chunk.length, '?').join(',');
          final lRows = await db.query(
            'transaction_items',
            where: 'tx_id IN ($ph)',
            whereArgs: chunk,
          );
          for (final lr in lRows) {
            final tid = (lr['tx_id'] as num?)?.toInt();
            if (tid != null) (linesByTx[tid] ??= []).add(lr);
          }
        }
        for (final entry in txById.entries) {
          final tr = entry.value;
          final txLines = linesByTx[entry.key];
          if (txLines == null || txLines.isEmpty) continue;
          final isRet = tr['_isRet'] == true;
          final txCur = '${tr['currency'] ?? defCode}'.trim();
          final txRate = ((tr['rate'] as num?) ?? 1.0).toDouble();
          final txAmount = ((tr['amount'] as num?) ?? 0.0).toDouble();
          var rawLineRev = 0.0;
          var txCost = 0.0;
          for (final l in txLines) {
            final q = ((l['quantity'] as num?) ?? 1.0).toDouble();
            final lt = ((l['total'] as num?) ??
                    (q * ((l['unit_price'] as num?) ?? 0.0)))
                .toDouble();
            rawLineRev += lt;
            final savedCost = ((l['cost_price'] as num?) ?? 0.0).toDouble();
            final lid = (l['item_id'] as num?)?.toInt();
            final im = lid != null ? itemMeta[lid] : null;
            final unitCost =
                savedCost > 0 ? savedCost : ((im?['buy_price'] as num?) ?? 0.0).toDouble();
            final rawCostCur = '${l['cost_currency'] ?? ''}'.trim();
            final costCur = rawCostCur.isNotEmpty
                ? rawCostCur
                : '${im?['currency'] ?? txCur}'.trim();
            final ufRaw = ((l['unit_factor'] as num?) ?? 1.0).toDouble();
            final uf = (ufRaw.isFinite && ufRaw > 0) ? ufRaw : 1.0;
            final unitCostInTxCur = CurrencyMath.convertWithBaseRate(
              unitCost,
              fromCurrency: costCur,
              toCurrency: txCur,
              baseRates: curRates,
              toBaseRateOverride: txRate,
            );
            txCost += unitCostInTxCur * q * uf;
          }
          final effectiveRev =
              (rawLineRev > 0 && txAmount < rawLineRev) ? txAmount : rawLineRev;
          final txProfitDef =
              toDef(effectiveRev - txCost, txCur, txRate);
          final txSalesDef = toDef(effectiveRev, txCur, txRate);
          realised += isRet ? -txProfitDef : txProfitDef;
          sales += isRet ? -txSalesDef : txSalesDef;
        }
      }
    }

    // تضمين حركات البيع اليدوية المسجّلة مباشرة في stock_moves دون فاتورة مرتبطة ([#sale:])
    // للحفاظ على احتساب الربح المحقق والمبيعات دون ازدواجية مع transaction_items.
    final manualSaleRows = await db.rawQuery(
      "SELECT s.quantity AS q, s.unit_price AS p, i.buy_price AS b, i.currency AS c "
      "FROM stock_moves s JOIN items i ON i.id = s.item_id "
      "WHERE s.kind = 'sale' "
      "AND COALESCE(NULLIF(TRIM(s.workspace_id), ''), ?) = ? "
      "AND (s.deleted_at IS NULL OR s.deleted_at = '') "
      "AND COALESCE(s.notes, '') NOT LIKE '%[#sale:%' "
      "AND NOT EXISTS (SELECT 1 FROM stock_moves r WHERE r.reverses_move_id = s.id AND COALESCE(NULLIF(TRIM(r.workspace_id), ''), ?) = ? AND COALESCE(TRIM(r.deleted_at), '') = '') "
      "AND (i.is_deleted = 0 OR i.is_deleted IS NULL) "
      "AND (i.deleted_at IS NULL OR TRIM(i.deleted_at) = '' OR TRIM(i.deleted_at) = 'null')",
      [requireWorkspaceId, requireWorkspaceId, requireWorkspaceId, requireWorkspaceId],
    );
    for (final r in manualSaleRows) {
      final q = ((r['q'] as num?) ?? 0.0).toDouble();
      final p = ((r['p'] as num?) ?? 0.0).toDouble();
      final b = ((r['b'] as num?) ?? 0.0).toDouble();
      final itemCur = '${r['c'] ?? defCode}'.trim();
      final safeCur = itemCur.isEmpty ? defCode : itemCur;
      sales += toDef(p * q, safeCur);
      realised += toDef((p - b) * q, safeCur);
    }
    // [R3-C09] طرح حركات المرتجع اليدوية غير المرتبطة بفاتورة ([#ret:]) من صافي المبيعات والربح.
    final manualRetRows = await db.rawQuery(
      "SELECT s.quantity AS q, s.unit_price AS p, i.buy_price AS b, i.currency AS c "
      "FROM stock_moves s JOIN items i ON i.id = s.item_id "
      "WHERE s.kind = 'return' "
      "AND s.workspace_id = ? "
      "AND (s.deleted_at IS NULL OR s.deleted_at = '') "
      "AND COALESCE(s.notes, '') NOT LIKE '%[#ret:%' "
      "AND NOT EXISTS (SELECT 1 FROM stock_moves r WHERE r.reverses_move_id = s.id AND COALESCE(NULLIF(TRIM(r.workspace_id), ''), ?) = ? AND COALESCE(TRIM(r.deleted_at), '') = '') "
      "AND (i.is_deleted = 0 OR i.is_deleted IS NULL) "
      "AND (i.deleted_at IS NULL OR TRIM(i.deleted_at) = '' OR TRIM(i.deleted_at) = 'null')",
      [requireWorkspaceId, requireWorkspaceId, requireWorkspaceId],
    );
    for (final r in manualRetRows) {
      final q = ((r['q'] as num?) ?? 0.0).toDouble();
      final p = ((r['p'] as num?) ?? 0.0).toDouble();
      final b = ((r['b'] as num?) ?? 0.0).toDouble();
      final itemCur = '${r['c'] ?? defCode}'.trim();
      final safeCur = itemCur.isEmpty ? defCode : itemCur;
      sales -= toDef(p * q, safeCur);
      realised -= toDef((p - b) * q, safeCur);
    }

    return {
      'items': all.length.toDouble(),
      // مفاتيح موحدة متوافقة مع التقارير (مع إبقاء الأسماء القديمة لتوافق الخلفيات)
      'stockCost': cost,
      'stockValue': value,
      'expectedProfit': expected,
      'realisedProfit': realised,
      'cost': cost,
      'value': value,
      'expected': expected,
      'realised': realised,
      'sales': sales,
      'low': low,
    };
  }

  // ==================== الإشعارات الداخلية ====================

  /// أقصى مدة للاحتفاظ بالإشعارات داخل أيقونة الجرس: 10 أيام
  static const Duration kNotificationRetention = Duration(days: 10);

  /// وقت بدء استخدام التطبيق للمستخدم/الجهاز (ISO8601).
  /// يضمن عدم ظهور أي إشعارات قديمة سابقة لأول استخدام للتطبيق للمستخدمين الجدد.
  Future<String> ensureFirstUseAt() async {
    final st = await settings();
    var firstUse = st['first_use_at'];
    if (firstUse != null && firstUse.trim().isNotEmpty) {
      return firstUse.trim();
    }

    final db = await _db;
    final devId = _deviceId;
    if (devId != null && devId.isNotEmpty) {
      final devRows = await db.query(
        'devices',
        columns: ['created_at'],
        where: 'id = ?',
        whereArgs: [devId],
        limit: 1,
      );
      if (devRows.isNotEmpty && devRows.first['created_at'] != null) {
        final devCreated = '${devRows.first['created_at']}'.trim();
        if (devCreated.isNotEmpty && devCreated != 'null') {
          await setSetting('first_use_at', devCreated);
          return devCreated;
        }
      }
    }

    final nowIso = DateTime.now().toIso8601String();
    await setSetting('first_use_at', nowIso);
    return nowIso;
  }

  /// تنظيف تلقائي للإشعارات الأقدم من 10 أيام لمنع تراكمها
  Future<void> purgeOldNotifications() async {
    try {
      final db = await _db;
      final cutoff =
          DateTime.now().subtract(kNotificationRetention).toIso8601String();
      await db.delete(
        'notifications',
        where:
            "created_at < ? OR created_at IS NULL OR TRIM(created_at) = '' OR TRIM(created_at) = 'null'",
        whereArgs: [cutoff],
      );
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L16215', e, stackTrace: st);
    }
  }

  /// يضيف إشعارًا داخليًا جديدًا (تنبيه مخزون، اكتمال نسخة، فشل مزامنة…).
  /// [entityType]/[entityId] يربطان الإشعار بسجل محدد (مثل 'tx' ورقمه)
  /// حتى يفتح الضغط على الإشعار العملية المقصودة مباشرة.
  Future<void> notify({
    required String title,
    String body = '',
    String kind = 'info',
    String entityType = '',
    String entityId = '',
  }) async {
    await purgeOldNotifications();
    final db = await _db;
    await db.insert('notifications', {
      'workspace_id': requireWorkspaceId, // (دفعة 57) عزل بالمساحة.
      'title': title,
      'body': body,
      'kind': kind,
      'seen': 0,
      'entity_type': entityType,
      'entity_id': entityId,
      'created_at': DateTime.now().toIso8601String(),
    });
  }

  /// عدد رسائل الدردشة الواردة غير المقروءة (لشارة أيقونة الدردشة).
  /// «غير مقروءة» = وصلت بعد آخر فتح لشاشة الدردشة (chatLastSeenAt)
  /// وليست من إرسالنا (sender ليس جهازنا ولا 'me').
  Future<int> unreadChatMessages() async {
    final db = await _db;
    final st = await settings();
    final lastSeen = st['chatLastSeenAt'] ?? '';
    final ourId = requireDeviceId;
    return Sqflite.firstIntValue(await db.rawQuery(
          "SELECT COUNT(*) FROM messages WHERE sender <> 'me' AND sender <> ? "
          'AND created_at > ?',
          [ourId, lastSeen],
        )) ??
        0;
  }

  /// يوسم كل رسائل الدردشة كمقروءة (يُستدعى عند فتح شاشة الدردشة).
  Future<void> markChatSeen() async {
    _ensureNotVisitMode();
    await setSetting('chatLastSeenAt', DateTime.now().toIso8601String());
  }

  /// آخر الإشعارات الداخلية (الأحدث أولًا).
  /// تطبق سياسة الاحتفاظ لمدة 10 أيام، وتمنع ظهور الإشعارات القديمة للمستخدم الجديد.
  Future<List<Map<String, Object?>>> notifications({int limit = 200}) async {
    await purgeOldNotifications();
    final db = await _db;
    final cutoff10d =
        DateTime.now().subtract(kNotificationRetention).toIso8601String();
    final firstUse = await ensureFirstUseAt();
    final effectiveCutoff =
        (firstUse.compareTo(cutoff10d) > 0) ? firstUse : cutoff10d;

    return db.query(
      'notifications',
      where:
          '(workspace_id = ? OR workspace_id IS NULL OR workspace_id = "") AND created_at >= ?',
      whereArgs: [requireWorkspaceId, effectiveCutoff],
      orderBy: 'id DESC',
      limit: limit,
    );
  }

  /// عدد الإشعارات غير المقروءة.
  /// تحترم مهلة الـ 10 أيام وتحجب إشعارات ما قبل أول استخدام للمستخدمين الجدد.
  Future<int> unreadNotifications() async {
    final db = await _db;
    final cutoff10d =
        DateTime.now().subtract(kNotificationRetention).toIso8601String();
    final firstUse = await ensureFirstUseAt();
    final effectiveCutoff =
        (firstUse.compareTo(cutoff10d) > 0) ? firstUse : cutoff10d;

    return Sqflite.firstIntValue(
          await db.rawQuery(
              'SELECT COUNT(*) FROM notifications '
              'WHERE seen = 0 AND (workspace_id = ? OR workspace_id IS NULL OR workspace_id = "") '
              'AND created_at >= ?',
              [requireWorkspaceId, effectiveCutoff]),
        ) ??
        0;
  }

  /// تعليم كل الإشعارات كمقروءة.
  Future<void> markAllNotificationsSeen() async {
    _ensureNotVisitMode();
    final db = await _db;
    final cutoff10d =
        DateTime.now().subtract(kNotificationRetention).toIso8601String();
    final firstUse = await ensureFirstUseAt();
    final effectiveCutoff =
        (firstUse.compareTo(cutoff10d) > 0) ? firstUse : cutoff10d;

    await db.update('notifications', {'seen': 1},
        where:
            '(workspace_id = ? OR workspace_id IS NULL OR workspace_id = "") AND created_at >= ?',
        whereArgs: [requireWorkspaceId, effectiveCutoff]);
  }

  // ==================== الإحصاءات ====================

  Future<Map<String, int>> counts() async {
    final db = await _db;
    Future<int> c(String t, [String? where]) async =>
        Sqflite.firstIntValue(
          await db.rawQuery(
            'SELECT COUNT(*) FROM $t${where == null ? '' : ' WHERE $where'}',
          ),
        ) ??
        0;
    return {
      'accounts': await c('accounts',
          "archived = 0 AND (deleted_at IS NULL OR TRIM(deleted_at) = '' OR LOWER(TRIM(deleted_at)) = 'null')"),
      'transactions': await c('transactions',
          "(deleted_at IS NULL OR TRIM(deleted_at) = '' OR LOWER(TRIM(deleted_at)) = 'null')"),
      'vouchers': await c('vouchers',
          "(deleted_at IS NULL OR TRIM(deleted_at) = '' OR LOWER(TRIM(deleted_at)) = 'null')"),
      'items': await c('items',
          "archived = 0 AND (is_deleted = 0 OR is_deleted IS NULL) AND (deleted_at IS NULL OR TRIM(deleted_at) = '' OR LOWER(TRIM(deleted_at)) = 'null')"),
      'trash': await c('trash'),
    };
  }

  /// ══════════════════════════════════════════════════════════════════════
  /// حلول وتفاصيل تعثر المزامنة (Sync Conflict Resolution)
  /// ══════════════════════════════════════════════════════════════════════

  /// جلب قائمة العمليات غير المتزامنة أو المتعثرة مع تفاصيلها وأسبابها
  Future<List<Map<String, Object?>>> getUnsyncedOperationsWithDetails({
    int limit = 50,
  }) async {
    final db = await _db;
    final rows = await db.rawQuery('''
      SELECT q.id AS queue_id, q.operation_id, q.status, q.target, q.attempts, q.last_error,
             q.next_try_at, q.created_at AS queued_at, q.updated_at AS queue_updated_at,
             o.entity_type, o.entity_id, o.op_type, o.payload, o.device_id, o.device_time AS op_created_at
      FROM sync_queue q
      LEFT JOIN operations o ON o.id = q.operation_id
      WHERE q.status IN ('failed', 'pending', 'syncing')
        AND COALESCE(o.entity_type, '') NOT IN ('chat_message', 'message')
      ORDER BY 
        CASE WHEN q.status = 'failed' THEN 0 ELSE 1 END,
        q.attempts DESC,
        q.created_at ASC
      LIMIT ?
    ''', [limit]);
    return SyncOpEnricher.enrichRows(
      db,
      rows,
      workspaceId: requireWorkspaceId,
    );
  }

  /// حذف وفك العمليات المتعارضة أو العالقة في طابور المزامنة
  Future<int> cancelConflictingOperations() async {
    _ensureNotVisitMode();
    final db = await _db;
    final now = DateTime.now().toIso8601String();
    final count = await db.update(
      'sync_queue',
      {
        'status': 'cancelled',
        'updated_at': now,
        'last_error': 'تم الإلغاء يدوياً لفك التعارض',
      },
      where: "status IN ('failed', 'pending', 'syncing')",
    );
    SyncDiagnostics.instance.reset();
    return count;
  }

  /// (الاسترداد الفوري لسيادة المدير)
  /// يعيد فوراً لجهاز المستخدم صفة المالك (is_owner=1) ووضع المساحة (host)
  /// ودور المدير الكامل (admin) مع كل الصلاحيات.
  Future<void> restoreManagerOwnership({bool syncToCloud = true}) async {
    _ensureNotVisitMode();
    if (await isWorkspaceExpelledOrRevoked()) {
      return;
    }
    final db = await _db;
    final now = DateTime.now().toIso8601String();
    final ownId = requireDeviceId;

    final prevOwnerRows = await db.query(
      'devices',
      columns: ['id', 'user_id'],
      where: 'is_owner = 1 AND id != ?',
      whereArgs: [ownId],
    );

    await db.transaction((txn) async {
      await txn.delete('sync_meta', where: "key = 'demotedToAgentBy'");
      await txn.insert(
        'settings',
        {'key': 'creatorDeviceId', 'value': ownId},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );

      // يُمنع تماماً تحويل أي جهاز أو مستخدم إلى دور «وكيل» تلقائياً؛
      // كل أجهزة المدير تبقى مدراء شريكة دون تخفيض رتبة أي طرف.
      await txn.update(
        'devices',
        {
          'is_owner': 1,
          'is_paired': 1,
          'revoked_at': '',
          'expelled_at': '',
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: [ownId],
      );
      // (2026-09-30) صف واحد محلي is_owner = 1 للجهاز النشط فقط مع الحفاظ
      // على أجهزة المالك الشريكة السابقة داخل coOwnerDeviceIds منعاً لحجر عملياتها.
      if (prevOwnerRows.isNotEmpty) {
        final existingCo = await txn.query(
          'sync_meta',
          columns: ['value'],
          where: "key = 'coOwnerDeviceIds'",
          limit: 1,
        );
        final coSet = <String>{
          if (existingCo.isNotEmpty)
            ...('${existingCo.first['value'] ?? ''}'
                .split(',')
                .map((e) => e.trim())
                .where((e) => e.isNotEmpty)),
          for (final r in prevOwnerRows)
            if ('${r['id'] ?? ''}'.trim().isNotEmpty &&
                '${r['id'] ?? ''}'.trim() != ownId)
              '${r['id'] ?? ''}'.trim(),
        };
        final sortedCo = coSet.toList()..sort();
        await txn.insert(
          'sync_meta',
          {'key': 'coOwnerDeviceIds', 'value': sortedCo.join(',')},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await txn.update(
        'devices',
        {'is_owner': 0, 'updated_at': now},
        where: 'id != ?',
        whereArgs: [ownId],
      );
      await txn.insert(
        'sync_meta',
        {'key': 'workspaceMode', 'value': 'host'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await txn.insert(
        'sync_meta',
        {'key': 'ownerDeviceId', 'value': ownId},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      final users = await txn.query('users', where: 'is_me = 1', limit: 1);
      final uid = users.isNotEmpty ? (users.first['id'] as int?) : _currentUserId;
      if (uid != null) {
        final permStr = defaultPerms(UserRole.admin)
            .entries
            .where((e) => e.value)
            .map((e) => e.key)
            .join(',');
        await txn.update(
          'users',
          {
            'role': 'admin',
            'permissions': permStr,
            'active': 1,
            'is_me': 1,
            'deleted_at': '',
            'updated_at': now,
          },
          where: 'id = ?',
          whereArgs: [uid],
        );
      }
    });
    await setSetting('account.type', 'enterprise');
    if (syncToCloud) {
      try {
        final stAfter = await settings();
        final url = effectiveBackendUrl(stAfter['cloudBackendUrl']);
        final ws = requireWorkspaceId;
        if (url.isNotEmpty && ws.isNotEmpty && ws != 'default') {
          final prevOwnerId = prevOwnerRows.isNotEmpty
              ? '${prevOwnerRows.first['id'] ?? ''}'
              : '';
          await CloudJoin.registerCreatorIfAbsent(
            this,
            backendUrl: url,
            workspaceId: ws,
            deviceId: ownId,
            forceOverwrite: prevOwnerId.isNotEmpty && prevOwnerId != ownId,
          ).timeout(const Duration(seconds: 6));
          await CloudJoin.syncRoster(this, db,
                  backendUrl: url, workspaceId: ws)
              .timeout(const Duration(seconds: 6));
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L16490', e, stackTrace: st);
      }
    }
  }

  /// حذف البيانات المحلية واستيراد نسخة السحابة كلياً كما هي (Download-then-Validate-then-Swap)
  Future<bool> wipeLocalAndImportCloudSnapshot({dynamic engine}) async {
    _ensureNotVisitMode();
    final bool amIOwnerBefore = await isWorkspaceOwner();
    var db = await _db;
    final st = await settings();
    final url = effectiveBackendUrl(st['cloudBackendUrl']);
    final ws = requireWorkspaceId;
    final ourId = requireDeviceId;
    final root =
        '${url.replaceAll(RegExp(r'/+$'), '')}/workspaces/${Uri.encodeComponent(ws)}';

    final pair = await UnifiedSnapshotReader.fetchWorkspaceSnapshotPair(
      root,
      fetchJson: CloudJoin.getJson,
      verifyIntegrity: true,
      throwOnIntegrityError: true,
      diagnosticTag: 'repo.wipeLocalAndImportCloudSnapshot',
    );
    final chosen = UnifiedSnapshotReader.selectFresherPair(pair.join, pair.live);
    final snap = chosen?.data;
    final snapshotCompactedTs = chosen?.freshnessMs ?? 0;
    final snapChecksum = chosen?.checksum ?? '';
    final snapCounts = chosen?.counts;
    final hasValidContent = chosen?.hasValidContent ?? false;

    if (!hasValidContent || snap == null) {
      // حظر صارم: لا نمسح أي جدول محلي إذا فشل التنزيل أو كانت اللقطة السحابية فارغة.
      throw StateError(
        'تعذر تنزيل نسخة المنشأة السحابية (joinSnapshot) أو أنها غير متوفرة حالياً. لم يتم مسح أي بيانات محلية حفاظاً على سلامة سجلاتك.',
      );
    }

    SnapshotApply.verifySnapshotIntegrity(
      snap,
      expectedChecksum: snapChecksum,
      expectedCounts: snapCounts,
    );

    await SnapshotApply.applySnapshot(
      () => _db,
      ourId,
      snap,
      mode: amIOwnerBefore
          ? SnapshotApplyMode.ownerRestore
          : SnapshotApplyMode.memberJoin,
      serverWatermarkMs: snapshotCompactedTs,
      expectedChecksum: snapChecksum,
      expectedCounts: snapCounts,
    );

    if (amIOwnerBefore) {
      await restoreManagerOwnership();
    }
    await ensureOrgLogoFileMaterialized();

    db = await _db;
    await db.delete('sync_queue');
    // حظر مسح جدول operations لمنع إعادة تطبيق السجل التاريخي السابق للّقطة،
    // مع وسْمها كـ is_pre_snapshot = 1 لعزلها عن مرجعية المخزون والتعارضات اللاحقة.
    await AppDatabase.ensureOperationsPreSnapshotColumn(db);
    try {
      await db.update(
        'operations',
        {'synced': 1, 'is_synced': 1, 'is_pre_snapshot': 1},
        where:
            'synced = 0 OR is_synced = 0 OR COALESCE(is_pre_snapshot, 0) = 0',
      );
    } catch (_) {
      try {
        await db.update(
          'operations',
          {'synced': 1, 'is_pre_snapshot': 1},
          where: 'synced = 0 OR COALESCE(is_pre_snapshot, 0) = 0',
        );
      } catch (_) {
        try {
          await db.update('operations', {'synced': 1}, where: 'synced = 0');
        } catch (e, st) {
          DiagnosticLogger.instance.recordError('repo.L16642', e, stackTrace: st);
        }
      }
    }

    var existingBarrierMs = 0;
    try {
      final bRows = await db.query(
        'sync_meta',
        columns: ['value'],
        where: 'key = ?',
        whereArgs: ['atomic_sync_barrier:$ws'],
        limit: 1,
      );
      if (bRows.isNotEmpty) {
        existingBarrierMs =
            CloudJoin.parseSyncMs(bRows.first['value']);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L16659', e, stackTrace: st);
    }

    await db.delete('sync_meta',
        where: 'key IN (?, ?, ?, ?)',
        whereArgs: [
          'last_synced_cursor:$ws',
          'last_synced_cursor',
          'lastCloudTs:$ws',
          'selfRevoked',
        ]);
    final effectiveBarrierMs = snapshotCompactedTs > existingBarrierMs
        ? snapshotCompactedTs
        : existingBarrierMs;
    if (effectiveBarrierMs > 0) {
      await db.insert(
        'sync_meta',
        {
          'key': 'last_synced_cursor:$ws',
          'value': '$effectiveBarrierMs',
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await db.insert(
        'sync_meta',
        {
          'key': 'lastCloudTs:$ws',
          'value': '$effectiveBarrierMs',
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await db.insert(
        'sync_meta',
        {
          'key': 'snapshotThroughTs:$ws',
          'value': '$effectiveBarrierMs',
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await db.insert(
        'sync_meta',
        {
          'key': 'atomic_sync_barrier:$ws',
          'value': '$effectiveBarrierMs',
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await db.insert(
        'sync_meta',
        {
          'key': 'healedCompactedTs:$ws',
          'value': '$effectiveBarrierMs',
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }

    try {
      await CashboxLedgerService.autoReconcileWorkspace(this);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'repo.wipe_cashbox_auto_reconcile',
        e,
        stackTrace: st,
      );
    }

    if (engine != null) {
      try {
        await engine.forceSyncNow(deepReconcile: true);
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L16718', e, stackTrace: st);
      }
    }
    SyncDiagnostics.instance.reset();
    return true;
  }

  /// استرجاع اسم الجهاز المنفّذ للعملية المالية من بيانات العملية (cashier_name / user_id)
  /// وسجل العمليات (operations) وجدول الأجهزة (devices).
  Future<String> txCreatorDeviceName(int? txId) async {
    if (txId == null) return '';
    try {
      final db = await _db;
      String cashierName = '';
      final txRows = await db.query(
        'transactions',
        columns: ['cashier_name'],
        where: 'id = ?',
        whereArgs: [txId],
        limit: 1,
      );
      if (txRows.isNotEmpty) {
        cashierName = '${txRows.first['cashier_name'] ?? ''}'.trim();
      }

      final allDevs = await db.rawQuery(
        '''
        SELECT d.id, d.name, d.user_id, u.name AS user_name
        FROM devices d
        LEFT JOIN users u ON u.id = d.user_id
        WHERE COALESCE(d.revoked_at, '') = '' AND COALESCE(d.expelled_at, '') = ''
        ''',
      );

      // 1) مطابقة الكاشير المسجل على العملية مع أجهزة المنشأة
      String matchedDevNameByCashier = '';
      if (cashierName.isNotEmpty) {
        final normCashier = cashierName.toLowerCase();
        for (final d in allDevs) {
          final dName = '${d['name'] ?? ''}'.trim();
          final uName = '${d['user_name'] ?? ''}'.trim();
          if (dName.toLowerCase() == normCashier ||
              uName.toLowerCase() == normCashier) {
            matchedDevNameByCashier = dName.isNotEmpty ? dName : uName;
            break;
          }
        }
      }

      // 2) فحص عملية الإنشاء الأولى (op_type = 'create') في جدول operations
      final ops = await db.rawQuery(
        '''
        SELECT device_id, user_id, op_type FROM operations
        WHERE entity_type = 'tx' AND entity_id = ?
          AND COALESCE(device_id, '') <> ''
        ORDER BY CASE WHEN op_type = 'create' THEN 0 ELSE 1 END,
                 timestamp ASC, rowid ASC
        LIMIT 1
        ''',
        ['$txId'],
      );

      if (ops.isNotEmpty) {
        final opUserId = (ops.first['user_id'] as num?)?.toInt();
        if (matchedDevNameByCashier.isEmpty &&
            opUserId != null &&
            opUserId > 0) {
          for (final d in allDevs) {
            final dUid = (d['user_id'] as num?)?.toInt();
            if (dUid == opUserId) {
              final dName = '${d['name'] ?? ''}'.trim();
              final uName = '${d['user_name'] ?? ''}'.trim();
              matchedDevNameByCashier = dName.isNotEmpty ? dName : uName;
              if (matchedDevNameByCashier.isNotEmpty) break;
            }
          }
        }
        final devId = '${ops.first['device_id'] ?? ''}'.trim();
        final opType = '${ops.first['op_type'] ?? ''}'.trim();
        // إذا كانت العملية الوحيدة في السجل هي update من جهازنا الحالي (بسبب استعادة أو إعادة بث)
        // وكان اسم الكاشير يشير صراحةً إلى جهاز عضو آخر، نعتمد جهاز الكاشير الحقيقي.
        if (matchedDevNameByCashier.isNotEmpty &&
            (devId == _deviceId && opType != 'create')) {
          return matchedDevNameByCashier;
        }
        if (devId.isNotEmpty) {
          for (final d in allDevs) {
            if ('${d['id'] ?? ''}'.trim() == devId) {
              final dName = '${d['name'] ?? ''}'.trim();
              if (dName.isNotEmpty) {
                if (devId == _deviceId &&
                    matchedDevNameByCashier.isNotEmpty &&
                    matchedDevNameByCashier.toLowerCase() !=
                        dName.toLowerCase()) {
                  return matchedDevNameByCashier;
                }
                return dName;
              }
            }
          }
          if (devId == _deviceId) {
            if (matchedDevNameByCashier.isNotEmpty) {
              return matchedDevNameByCashier;
            }
            return await deviceName(this);
          }
          if (matchedDevNameByCashier.isNotEmpty) {
            return matchedDevNameByCashier;
          }
          return devId.length > 10 ? devId.substring(0, 10) : devId;
        }
      }

      if (matchedDevNameByCashier.isNotEmpty) {
        return matchedDevNameByCashier;
      }
      if (cashierName.isNotEmpty) {
        return cashierName;
      }
      return '';
    } catch (e) {
      debugPrint('Repo.txCreatorDeviceName error: $e');
      return '';
    }
  }

  /// استرجاع ملخص مختصر للأصناف المرتبطة بمجموعة عمليات.
  Future<Map<int, String>> batchTxItemsSummary(
    Iterable<int> txIds, {
    int maxItems = 2,
    bool withQty = false,
  }) async {
    final ids = txIds.where((id) => id > 0).toSet().toList();
    if (ids.isEmpty) return const {};
    final result = <int, String>{};
    try {
      final db = await _db;
      final placeholders = List.filled(ids.length, '?').join(',');
      final rows = await db.rawQuery(
        'SELECT tx_id, name, quantity FROM transaction_items '
        'WHERE tx_id IN ($placeholders) ORDER BY id ASC',
        ids,
      );
      final grouped = <int, List<String>>{};
      for (final r in rows) {
        final txId = (r['tx_id'] as num?)?.toInt();
        final name = '${r['name'] ?? ''}'.trim();
        if (txId == null || name.isEmpty) continue;
        final qty = (r['quantity'] as num?)?.toDouble() ?? 0.0;
        final label = (withQty && qty > 0 && qty != 1)
            ? '$name (×${Fmt.qty(qty)})'
            : name;
        grouped.putIfAbsent(txId, () => <String>[]).add(label);
      }
      for (final entry in grouped.entries) {
        final names = entry.value;
        if (names.isEmpty) continue;
        if (names.length <= maxItems) {
          result[entry.key] = names.join('، ');
        } else {
          final rest = names.length - maxItems;
          result[entry.key] = '${names.take(maxItems).join('، ')} +$rest';
        }
      }
    } catch (e) {
      debugPrint('Repo.batchTxItemsSummary error: $e');
    }
    return result;
  }

  /// استرجاع اسم الكاشير أو الجهاز المنفّذ لكل عملية ضمن القائمة دفعة واحدة.
  Future<Map<int, String>> batchTxExecutors(List<Tx> txs) async {
    if (txs.isEmpty) return const {};
    final result = <int, String>{};
    try {
      final missingIds = <String>[];
      for (final t in txs) {
        final id = t.id;
        if (id == null) continue;
        final cashier = t.cashierName.trim();
        if (cashier.isNotEmpty) {
          result[id] = cashier;
        } else {
          missingIds.add('$id');
        }
      }
      if (missingIds.isEmpty) return result;

      final db = await _db;
      final placeholders = List.filled(missingIds.length, '?').join(',');
      final batch = await Future.wait<Object>([
        db.query('devices', columns: ['id', 'name']),
        deviceName(this),
        db.rawQuery(
          "SELECT entity_id, device_id FROM operations "
          "WHERE entity_type = 'tx' AND entity_id IN ($placeholders) "
          "ORDER BY timestamp ASC",
          missingIds,
        ),
      ]);
      final devRows = batch[0] as List<Map<String, Object?>>;
      final myDevName = (batch[1] as String).trim();
      final opRows = batch[2] as List<Map<String, Object?>>;

      final devNameById = <String, String>{};
      for (final r in devRows) {
        final id = '${r['id'] ?? ''}'.trim();
        final name = '${r['name'] ?? ''}'.trim();
        if (id.isNotEmpty && name.isNotEmpty) {
          devNameById[id] = name;
        }
      }
      for (final r in opRows) {
        final txId = int.tryParse('${r['entity_id'] ?? ''}');
        if (txId == null || result.containsKey(txId)) continue;
        final devId = '${r['device_id'] ?? ''}'.trim();
        if (devId.isEmpty) continue;
        final resolved = devNameById[devId] ??
            (devId == _deviceId && myDevName.isNotEmpty
                ? myDevName
                : (devId.length > 10 ? devId.substring(0, 10) : devId));
        if (resolved.isNotEmpty) {
          result[txId] = resolved;
        }
      }

      for (final t in txs) {
        final id = t.id;
        if (id == null) continue;
        if ((result[id] ?? '').trim().isNotEmpty) continue;
        final explicitDev = t.deviceId.trim();
        if (explicitDev.isNotEmpty) {
          result[id] = devNameById[explicitDev] ??
              (explicitDev == _deviceId && myDevName.isNotEmpty
                  ? myDevName
                  : (explicitDev.length > 10
                      ? explicitDev.substring(0, 10)
                      : explicitDev));
        } else if (myDevName.isNotEmpty) {
          result[id] = myDevName;
        }
      }
    } catch (e) {
      debugPrint('Repo.batchTxExecutors error: $e');
    }
    return result;
  }

  /// السياق الحقيقي لعرض الإجماليات: المدير يرى إجمالي المنشأة، بينما العضو أو
  /// المشغّل المقيّد يرى إجمالي العمليات التي نفّذها هذا الجهاز نفسه.
  Future<
      ({
        bool isManagerScope,
        String deviceId,
        int? userId,
        Map<int, String> opDeviceByTxId,
      })> totalsScopeContext() async {
    if (!hasCustomDatabaseProvider && !AppDatabase.hasOpenDatabase) {
      return (
        isManagerScope: true,
        deviceId: (_deviceId ?? '').trim(),
        userId: null,
        opDeviceByTxId: const <int, String>{},
      );
    }
    var mode = 'standalone';
    try {
      mode = await workspaceMode();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L16985', e, stackTrace: st);
    }
    var isOwner = mode != 'member';
    try {
      isOwner = await isWorkspaceOwner();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L16989', e, stackTrace: st);
    }
    AppUser? me;
    try {
      me = await currentUser();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L16993', e, stackTrace: st);
    }
    final isManagerRole = me == null ||
        me.role == UserRole.admin ||
        me.role == UserRole.agent ||
        me.role == UserRole.accountant;
    final isManager =
        mode == 'standalone' ? isManagerRole : (isOwner && isManagerRole);

    var myDev = (_deviceId ?? '').trim();
    if (myDev.isEmpty) {
      try {
        final db = await _db;
        final meta = await db.query(
          'sync_meta',
          columns: ['value'],
          where: "key = 'deviceId'",
          limit: 1,
        );
        if (meta.isNotEmpty) {
          myDev = '${meta.first['value'] ?? ''}'.trim();
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L17014', e, stackTrace: st);
      }
    }
    if (isManager) {
      return (
        isManagerScope: true,
        deviceId: myDev,
        userId: me?.id,
        opDeviceByTxId: const <int, String>{},
      );
    }

    final opDevMap = <int, String>{};
    try {
      final db = await _db;
      final missingDevRows = await db.rawQuery(
        "SELECT id FROM transactions WHERE COALESCE(TRIM(device_id), '') = '' AND COALESCE(deleted_at, '') = '' AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?",
        [requireWorkspaceId, requireWorkspaceId],
      );
      if (missingDevRows.isNotEmpty) {
        final ids = [
          for (final r in missingDevRows)
            if (r['id'] != null) '${r['id']}',
        ];
        const chunkSize = 450;
        for (var i = 0; i < ids.length; i += chunkSize) {
          final end =
              (i + chunkSize < ids.length) ? i + chunkSize : ids.length;
          final chunk = ids.sublist(i, end);
          final ph = List.filled(chunk.length, '?').join(',');
          final opRows = await db.query(
            'operations',
            columns: ['entity_id', 'device_id'],
            where:
                "entity_type = 'tx' AND op_type = 'create' AND entity_id IN ($ph)",
            whereArgs: chunk,
          );
          for (final r in opRows) {
            final tid = int.tryParse('${r['entity_id'] ?? ''}');
            final dev = '${r['device_id'] ?? ''}'.trim();
            if (tid != null && dev.isNotEmpty && !opDevMap.containsKey(tid)) {
              opDevMap[tid] = dev;
            }
          }
        }
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('repo.L17058', e, stackTrace: st);
    }

    return (
      isManagerScope: false,
      deviceId: myDev,
      userId: me?.id,
      opDeviceByTxId: opDevMap,
    );
  }

  static bool txBelongsToTotalsScope(
    Tx t, {
    required bool isManagerScope,
    required String deviceId,
    int? userId,
    Map<int, String> opDeviceByTxId = const {},
  }) {
    if (isManagerScope) return true;
    final txDev = t.deviceId.trim().isNotEmpty
        ? t.deviceId.trim()
        : (t.id != null ? (opDeviceByTxId[t.id!] ?? '').trim() : '');
    if (txDev.isNotEmpty) {
      return deviceId.isNotEmpty && txDev == deviceId;
    }
    if (userId != null && t.createdByUserId != null) {
      return t.createdByUserId == userId;
    }
    return false;
  }

  /// تقييم ملخص الحصاد اليومي الذكي للمبيعات حسب صلاحية الجهاز (مدير / عضو).
  Future<DailyHarvestSummary> evaluateDailyHarvest({
    DateTime? date,
    bool? isManagerOverride,
  }) =>
      DailyHarvestService.evaluate(
        this,
        date: date,
        isManagerOverride: isManagerOverride,
      );

  /// فحص وإصدار إشعار الحصاد اليومي الذكي إذا لم يُعرض بعد لهذا اليوم.
  Future<DailyHarvestSummary?> checkAndEmitDailyHarvest({
    DateTime? date,
    bool force = false,
    bool? isManagerOverride,
  }) =>
      DailyHarvestService.checkAndNotify(
        this,
        date: date,
        force: force,
        isManagerOverride: isManagerOverride,
      );

  // ==================== المشتريات وبضاعة الجملة (ملاحظة #4) ====================

  /// حفظ فاتورة مشتريات جملة ذرياً: تحديث المخزون، التكلفة/سعر البيع/الصلاحية الاختيارية،
  /// وحساب المورد وطريقة الدفع (نقدي / آجل / دفع جزئي).
  Future<int> savePurchaseInvoice({
    int? supplierId,
    required String paymentMode, // 'cash' | 'credit' | 'partial'
    double paidAmount = 0,
    required List<PurchaseLineInput> lines,
    required DateTime date,
    String currency = 'YER',
    String reference = '',
    String notes = '',
    bool updateItemCost = true,
    bool updateItemSellPrice = false,
    List<Item> pendingNewItems = const <Item>[],
    int? cashboxId,
    int? warehouseId,
  }) async {
    await _ensureCan('add_tx');
    await _ensureNotAuditLockedDate(date);
    if (lines.isEmpty) {
      throw StateError('أضف صنفاً واحداً على الأقل لفاتورة المشتريات.');
    }
    final pendingByTempId = <int, Item>{
      for (final p in pendingNewItems)
        if (p.id != null && p.id! < 0) p.id!: p,
    };
    final usedPendingTempIds = <int>{};
    for (final l in lines) {
      if (l.itemId <= 0) {
        if (!pendingByTempId.containsKey(l.itemId)) {
          throw StateError('معرّف الصنف غير صالح.');
        }
        usedPendingTempIds.add(l.itemId);
      }
      if (!l.quantity.isFinite || l.quantity <= 0) {
        throw StateError('كمية الصنف «${l.name}» يجب أن تكون أكبر من صفر.');
      }
      if (!l.buyPrice.isFinite || l.buyPrice < 0) {
        throw StateError('سعر شراء الصنف «${l.name}» غير صالح.');
      }
      if (!l.unitFactor.isFinite || l.unitFactor <= 0) {
        throw StateError('معامل تحويل الوحدة للصنف «${l.name}» غير صالح.');
      }
    }
    final mode = paymentMode.trim().toLowerCase();
    if (mode != 'cash' && mode != 'credit' && mode != 'partial') {
      throw StateError('طريقة الدفع غير صالحة.');
    }
    if ((mode == 'credit' || mode == 'partial') && supplierId == null) {
      throw StateError('اختر المورد للشراء الآجل أو الدفع الجزئي.');
    }

    final totalRaw = lines.fold<double>(0, (s, l) => s + l.total);
    final defCurCode = (await getSetting('defaultCurrency') ?? 'YER')
        .trim()
        .toUpperCase();
    final invCurCode = currency.trim().toUpperCase();
    if (invCurCode.isNotEmpty && defCurCode.isNotEmpty && invCurCode != defCurCode) {
      final unconfigured = await unconfiguredForeignCurrencies();
      if (unconfigured.any((c) => c.code.trim().toUpperCase() == invCurCode)) {
        debugPrint(
          '[R3-H05] تحذير: فاتورة مشتريات بعملة $invCurCode غير مضبوطة السعر '
          '(سعرها الافتراضي 1.0 مقابل العملة الأساسية $defCurCode).',
        );
      }
    }
    final dec = await _decimalsOf(currency);
    final total = Fmt.roundMoney(totalRaw, dec);
    if (total <= 0) {
      throw StateError('إجمالي فاتورة المشتريات يجب أن يكون أكبر من صفر.');
    }
    final paid = Fmt.roundMoney(paidAmount, dec);
    if (mode == 'partial' && (paid <= 0 || paid >= total)) {
      throw StateError('المبلغ المدفوع مقدماً يجب أن يكون أكبر من صفر وأقل من الإجمالي.');
    }

    final db = await _db;
    final me = await activeShiftOperatorUser();
    final nowDt = DateTime.now();
    final now = nowDt.toIso8601String();
    final st = await settings();
    final autoSync = st['cloudAutoSync'] == '1';
    final syncState = autoSync ? 'pending' : 'local';

    final pendingThumbB64 = <int, String>{};
    if (usedPendingTempIds.isNotEmpty) {
      final perms = await effectivePermissions().timeout(
        const Duration(seconds: 3),
        onTimeout: () => EffectivePermissions.none(''),
      );
      if (!perms.isActive || (!perms.isAdmin && !perms.canManageItems)) {
        throw StateError('ليس لديك صلاحية إضافة أصناف جديدة.');
      }
      final allowMediaSync = SubscriptionGuard.isLocalMediaSyncAllowed(
        await getSetting('allow_cloud_media_sync'),
      );
      if (allowMediaSync) {
        for (final tempId in usedPendingTempIds) {
          final imgPath = pendingByTempId[tempId]!.image.trim();
          if (imgPath.isNotEmpty) {
            pendingThumbB64[tempId] =
                await MediaPaths.encodeRawItemImageBase64(imgPath);
          }
        }
      }
    }

    late final int txId;
    await db.transaction((txn) async {
      final rec = SyncRecorder(
        db: txn,
        deviceId: requireDeviceId,
        workspaceId: requireWorkspaceId,
        userId: me?.id ?? await _effectiveActorUserId(executor: txn),
      );
      final resolvedIds = <int, int>{};
      if (usedPendingTempIds.isNotEmpty) {
        for (final tempId in usedPendingTempIds) {
          final draftItem = pendingByTempId[tempId]!;
          await _validateItemBarcodesAndUnits(
            ex: txn,
            it: draftItem.copyWith(id: null),
            enforceMinBarcodeLength: false,
          );
          var secId = draftItem.sectionId;
          if (draftItem.categoryId != null) {
            final catRows = await txn.query(
              'item_categories',
              columns: ['section_id'],
              where: 'id = ?',
              whereArgs: [draftItem.categoryId],
              limit: 1,
            );
            final catSid =
                catRows.isEmpty ? null : catRows.first['section_id'] as int?;
            if (catSid != null) secId = catSid;
          }
          final nextPlu = await AppDatabase.nextPlu(txn, workspaceId: _workspaceId);
          final realItemId = newGlobalId();
          final toInsert = draftItem.copyWith(
            id: realItemId,
            plu: nextPlu,
            sectionId: secId,
            quantity: 0.0,
          );
          final itemMap = toInsert.toMap()
            ..['id'] = realItemId
            ..['created_at'] = now
            ..['updated_at'] = now
            ..['workspace_id'] = requireWorkspaceId;
          await txn.insert('items', itemMap);
          try {
            final effectiveWs = (_workspaceId ?? '').trim().isEmpty
                ? 'default'
                : _workspaceId!.trim();
            await txn.insert(
              'sync_meta',
              {'key': 'last_plu:$effectiveWs', 'value': '$nextPlu'},
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          } catch (e, st) {
            DiagnosticLogger.instance.recordError('repo.L17274', e, stackTrace: st);
          }
          final itemPayload = Map<String, Object?>.from(itemMap)
            ..['id'] = realItemId;
          final b64 = pendingThumbB64[tempId] ?? '';
          if (b64.isNotEmpty) itemPayload['thumb_b64'] = b64;
          await rec.record(
            entityType: EntityKind.item,
            entityId: '$realItemId',
            opType: OpKind.create,
            payload: itemPayload,
          );
          resolvedIds[tempId] = realItemId;
        }
      }
      final resolvedLines = <PurchaseLineInput>[
        for (final l in lines)
          PurchaseLineInput(
            itemId: resolvedIds[l.itemId] ?? l.itemId,
            name: l.name,
            unit: l.unit,
            quantity: l.quantity,
            buyPrice: l.buyPrice,
            sellPrice: l.sellPrice,
            expiryDate: l.expiryDate,
            unitFactor: l.normalizedUnitFactor,
          ),
      ];
      String supplierName = '';
      if (supplierId != null) {
        final sRows = await txn.query(
          'accounts',
          columns: ['id', 'name', 'kind', 'currency'],
          where: "id = ? AND COALESCE(deleted_at,'') = ''",
          whereArgs: [supplierId],
          limit: 1,
        );
        if (sRows.isEmpty) {
          throw StateError('حساب المورد غير موجود.');
        }
        supplierName = '${sRows.first['name'] ?? ''}'.trim();
        final supCurrency = '${sRows.first['currency'] ?? ''}'.trim();
        if (supCurrency.isNotEmpty &&
            supCurrency.toUpperCase() != currency.trim().toUpperCase()) {
          throw StateError(
            'عملة فاتورة المشتريات (${currency.trim()}) لا تطابق عملة المورد «$supplierName» ($supCurrency).',
          );
        }
      }

      var ref = reference.trim();
      if (ref.isEmpty) {
        ref = await _nextSequence(txn, 'counter_tx', table: 'transactions');
      }

      final opType = mode == 'cash'
          ? (supplierId != null ? OpType.expense : OpType.outflow)
          : OpType.credit;
      final accKind =
          supplierId != null ? AccountKind.supplier : AccountKind.general;
      final modeLabel = switch (mode) {
        'cash' => 'نقداً',
        'credit' => 'آجل',
        _ => 'جزئي (مدفوع $paid)',
      };
      final desc = supplierName.isNotEmpty
          ? 'فاتورة مشتريات ($modeLabel) — $supplierName'
          : 'فاتورة مشتريات نقدية (${resolvedLines.length} أصناف)';
      final metaNotes = [
        if (notes.trim().isNotEmpty) notes.trim(),
        '[PURCHASE_MODE:$mode]',
        if (mode == 'partial') '[PURCHASE_PAID:$paid]',
      ].join('\n');

      txId = newGlobalId();
      final purchaseWhId =
          warehouseId ?? await _resolveDefaultWarehouseIdInTxn(txn);
      final purchaseShiftId = await ShiftService.ensureOpenShiftIdInTxn(
        txn,
        workspaceId: requireWorkspaceId,
        deviceId: _deviceId ?? '',
        user: me,
      );
      final purchaseCurRates = await _loadCurrencyRatesInEx(txn);
      final purchaseRate =
          purchaseCurRates[currency.trim().toUpperCase()] ?? 1.0;
      final tx = Tx(
        id: txId,
        accountId: supplierId,
        accountKind: accKind,
        type: opType,
        amount: total,
        currency: currency,
        rate: purchaseRate,
        description: desc,
        reference: ref,
        notes: metaNotes,
        category: 'مشتريات',
        syncState: syncState,
        createdByUserId: me?.id,
        cashierName: me?.name ?? '',
        shiftId: purchaseShiftId,
        docKind: 'purchase',
        deviceId: _deviceId ?? '',
        cashboxId: cashboxId,
        warehouseId: purchaseWhId,
        date: date,
        createdAt: nowDt,
        updatedAt: nowDt,
      );
      final map = tx.toMap();
      map['workspace_id'] = requireWorkspaceId;
      map['id'] = txId;
      map['created_at'] = now;
      map['updated_at'] = now;
      await txn.insert('transactions', map);
      final resolvedCbId = await _syncCashboxMoveForTxInTxn(
        txn,
        rec,
        txId: txId,
        type: opType,
        amount: total,
        currency: currency,
        rate: purchaseRate,
        explicitCashboxId: cashboxId,
        shiftId: purchaseShiftId,
        date: date,
        description: desc,
        refKind: 'purchase',
        actorUserId: me?.id,
      );
      if (resolvedCbId != null) map['cashbox_id'] = resolvedCbId;

      for (final l in resolvedLines) {
        final factor = l.normalizedUnitFactor;
        // [WAC-H2] توحيد دقة تكلفة الوحدة الأساسية إلى 4 منازل على الأقل لمطابقة stock_moves و WAC
        final costLineDec = dec < 4 ? 4 : dec;
        final baseCost = factor > 1.0001
            ? Fmt.roundMoney(l.buyPrice / factor, costLineDec)
            : l.buyPrice;
        final line = InvoiceLine(
          txId: txId,
          itemId: l.itemId,
          name: l.name,
          unit: l.unit,
          quantity: l.quantity,
          unitPrice: l.buyPrice,
          total: Fmt.roundMoney(l.total, dec),
          costPrice: baseCost,
          costCurrency: currency,
          unitFactor: factor,
        );
        final lm = line.toMap(transactionId: txId);
        lm['workspace_id'] = requireWorkspaceId;
        lm['id'] = newGlobalId();
        await txn.insert('transaction_items', lm);
      }

      final savedPayload = Map<String, Object?>.from(map)
        ..['id'] = txId
        ..['items'] = await _lineMaps(txn, txId);
      await rec.record(
        entityType: EntityKind.tx,
        entityId: '$txId',
        opType: OpKind.create,
        payload: savedPayload,
      );

      // دفعة مقدمة على فاتورة المشتريات الجزئية (تُخصم من ذمة المورد وتُسجل منصرفاً نقدياً)
      if (mode == 'partial' && paid > 0 && supplierId != null) {
        final compNowDt = nowDt.add(const Duration(milliseconds: 1));
        final compNow = compNowDt.toIso8601String();
        final compRef =
            await _nextSequence(txn, 'counter_tx', table: 'transactions');
        final compId = newGlobalId();
        final compTx = Tx(
          id: compId,
          accountId: supplierId,
          accountKind: AccountKind.supplier,
          type: OpType.outflow,
          amount: paid,
          currency: currency,
          rate: purchaseRate,
          description: 'دفعة مقدمة — فاتورة مشتريات #$ref',
          reference: compRef,
          notes: '[#pur_pay:$txId]',
          category: 'مشتريات',
          syncState: syncState,
          createdByUserId: me?.id,
          cashierName: me?.name ?? '',
          shiftId: purchaseShiftId,
          docKind: 'purchase_payment',
          deviceId: _deviceId ?? '',
          cashboxId: cashboxId,
          date: date,
          createdAt: compNowDt,
          updatedAt: compNowDt,
        );
        final compMap = compTx.toMap();
        compMap['workspace_id'] = requireWorkspaceId;
        compMap['id'] = compId;
        compMap['created_at'] = compNow;
        compMap['updated_at'] = compNow;
        await txn.insert('transactions', compMap);
        final compCbId = await _syncCashboxMoveForTxInTxn(
          txn,
          rec,
          txId: compId,
          type: OpType.outflow,
          amount: paid,
          currency: currency,
          rate: purchaseRate,
          explicitCashboxId: cashboxId,
          shiftId: purchaseShiftId,
          date: date,
          description: 'دفعة مقدمة — فاتورة مشتريات #$ref',
          refKind: 'purchase_payment',
          actorUserId: me?.id,
        );
        if (compCbId != null) compMap['cashbox_id'] = compCbId;
        await rec.record(
          entityType: EntityKind.tx,
          entityId: '$compId',
          opType: OpKind.create,
          payload: Map<String, Object?>.from(compMap)
            ..['id'] = compId
            ..['items'] = const <Map<String, Object?>>[],
          explicitTime: compNowDt,
        );
      }

      // جلب أسعار صرف العملات لتحديث التكلفة بمتوسط مرجح وحماية عملة الصنف الأساسية.
      final curRates = <String, double>{
        for (final c in kDefaultCurrencies)
          c.code.trim().toUpperCase():
              (c.rate.isFinite && c.rate > 0) ? c.rate : 1.0,
      };
      final curDecs = <String, int>{
        for (final c in kDefaultCurrencies)
          c.code.trim().toUpperCase(): c.decimal,
      };
      try {
        final curRows = await txn.query(
          'currencies',
          columns: const ['code', 'rate', 'decimal'],
          where: 'workspace_id = ?',
          whereArgs: [requireWorkspaceId],
        );
        for (final cr in curRows) {
          final code = '${cr['code'] ?? ''}'.trim().toUpperCase();
          final rate = (cr['rate'] as num?)?.toDouble() ?? 1.0;
          final d = (cr['decimal'] as num?)?.toInt();
          if (code.isNotEmpty && rate.isFinite && rate > 0) {
            curRates[code] = rate;
          }
          if (code.isNotEmpty && d != null && d >= 0 && d <= 6) {
            curDecs[code] = d;
          }
        }
      } catch (e, st) {
        DiagnosticLogger.instance.recordError('repo.L17532', e, stackTrace: st);
      }
      double? convertCur(double amount, String fromCur, String toCur) {
        final f = fromCur.trim().toUpperCase();
        final to = toCur.trim().toUpperCase();
        if (f.isEmpty || to.isEmpty || f == to) return amount;
        final rf = curRates[f];
        final rt = curRates[to];
        if (rf == null || rt == null || rf <= 0 || rt <= 0) return null;
        return (amount * rf) / rt;
      }

      // تحديث المخزون بالوحدة الأساسية الصغرى + تحديث التكلفة/سعر البيع/الصلاحية
      for (final l in resolvedLines) {
        final existingItemRows = await txn.query(
          'items',
          columns: ['id', 'currency', 'units_json', 'buy_price', 'quantity'],
          where: 'id = ?',
          whereArgs: [l.itemId],
          limit: 1,
        );
        final itemCur = existingItemRows.isNotEmpty
            ? '${existingItemRows.first['currency'] ?? ''}'.trim()
            : '';
        final existingUnits = existingItemRows.isNotEmpty
            ? ItemUnit.decodeList(existingItemRows.first['units_json'])
            : const <ItemUnit>[];

        final factor = l.normalizedUnitFactor;
        final baseUnitBuyPrice = factor > 1.0001
            ? Fmt.roundMoney(l.buyPrice / factor, dec < 4 ? 4 : dec)
            : l.buyPrice;

        final targetCur = itemCur.isNotEmpty ? itemCur : currency.trim();
        final sameCurrency =
            itemCur.isEmpty || itemCur.toUpperCase() == currency.trim().toUpperCase();
        final willUpdateSellPrice = updateItemSellPrice &&
            l.sellPrice != null &&
            l.sellPrice! >= 0;
        final patch = <String, Object?>{};
        final convertedNewBuy = sameCurrency
            ? baseUnitBuyPrice
            : convertCur(baseUnitBuyPrice, currency, targetCur);
        final targetDec = curDecs[targetCur.toUpperCase()] ?? dec;
        // [WAC-H1] منع تبديل عملة الصنف البسيط صامتاً إن كانت له حركات/فواتير سابقة
        var itemHasHistory = false;
        if (!sameCurrency && convertedNewBuy == null) {
          final priorMoveCnt = await txn.rawQuery(
            "SELECT COUNT(*) AS c FROM stock_moves WHERE item_id = ? AND COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ? AND COALESCE(deleted_at,'') = '' AND notes NOT LIKE ? AND NOT EXISTS (SELECT 1 FROM stock_moves r WHERE r.reverses_move_id = stock_moves.id AND COALESCE(NULLIF(TRIM(r.workspace_id), ''), ?) = ? AND COALESCE(TRIM(r.deleted_at), '') = '')",
            [l.itemId, requireWorkspaceId, requireWorkspaceId, '%[#pur:$txId]%', requireWorkspaceId, requireWorkspaceId],
          );
          final priorLineCnt = await txn.rawQuery(
            'SELECT COUNT(*) AS c FROM transaction_items WHERE item_id = ? AND tx_id != ?',
            [l.itemId, txId],
          );
          final mc = ((priorMoveCnt.firstOrNull?['c'] as num?) ?? 0).toInt();
          final lc = ((priorLineCnt.firstOrNull?['c'] as num?) ?? 0).toInt();
          itemHasHistory = mc > 0 || lc > 0;
        }
        final switchSimpleItemCurrency = !sameCurrency &&
            convertedNewBuy == null &&
            !itemHasHistory &&
            willUpdateSellPrice &&
            factor <= 1.0001 &&
            existingUnits.isEmpty;

        final effectivePurchaseUnitCost = switchSimpleItemCurrency
            ? baseUnitBuyPrice
            : (convertedNewBuy ?? 0.0);
        final shouldUpdateWacLayer = updateItemCost &&
            (switchSimpleItemCurrency || convertedNewBuy != null);

        await _applyStockMoveInTxn(
          txn,
          rec,
          StockMove(
            itemId: l.itemId,
            quantity: l.baseQuantity,
            kind: StockKind.purchase,
            unitPrice: baseUnitBuyPrice,
            unitCost: effectivePurchaseUnitCost,
            accountId: supplierId,
            warehouseId: purchaseWhId,
            date: date,
            createdAt: nowDt,
            notes: factor > 1.0001
                ? 'مشتريات #$ref (${Fmt.qty(l.quantity)} ${l.unit} × ${Fmt.qty(factor)}) [#pur:$txId]'
                : 'مشتريات #$ref [#pur:$txId]',
          ),
          effectiveUnitCostOverride: effectivePurchaseUnitCost,
          updateWacValuation: shouldUpdateWacLayer,
        );

        if (updateItemCost) {
          if (switchSimpleItemCurrency) {
            patch['buy_price'] = StockLedgerMath.roundCost(
              baseUnitBuyPrice,
              currencyDecimals: targetDec,
            );
          } else if (convertedNewBuy != null) {
            final updatedWac = await StockLedgerStore.loadItemValuation(
              txn,
              workspaceId: requireWorkspaceId,
              itemId: l.itemId,
              fallbackBuyPrice: convertedNewBuy,
              fallbackQty: l.baseQuantity,
              currencyDecimals: targetDec,
            );
            patch['buy_price'] = updatedWac.wacCost;
          } else if (!sameCurrency) {
            // [WAC-M1] تنبيه صريح عند تعذّر تحويل التكلفة لتحديث WAC
            debugPrint(
              'savePurchaseInvoice WAC warning: cannot convert cost for item ${l.itemId} from $currency to $targetCur (missing FX rate).',
            );
            await logActivityTx(
              txn,
              'تنبيه: تعذّر تحديث متوسط تكلفة الصنف "${l.name}" لاختلاف العملة ($currency ← $targetCur) وعدم توفر سعر صرف.',
              'item',
              '${l.itemId}',
            );
          }
        }
        if (willUpdateSellPrice) {
          final convertedSell = sameCurrency
              ? l.sellPrice!
              : convertCur(l.sellPrice!, currency, targetCur);
          final nextSell = switchSimpleItemCurrency
              ? l.sellPrice!
              : (convertedSell != null
                  ? Fmt.roundMoney(convertedSell, targetDec)
                  : null);
          if (nextSell != null) {
            if (factor <= 1.0001) {
              patch['sell_price'] = nextSell;
            } else {
              var matchedUnit = false;
              final updatedUnits = <ItemUnit>[
                for (final u in existingUnits)
                  if ((u.normalizedFactor - factor).abs() < 1e-6 &&
                      u.name.trim() == l.unit.trim())
                    (() {
                      matchedUnit = true;
                      return u.copyWith(sellPrice: nextSell);
                    })()
                  else
                    u,
              ];
              if (matchedUnit) {
                patch['units_json'] = ItemUnit.encodeList(updatedUnits);
              }
            }
          }
          if (switchSimpleItemCurrency) {
            patch['currency'] = currency;
          }
        }
        if (l.expiryDate != null && l.expiryDate!.trim().isNotEmpty) {
          patch['expiry_date'] = l.expiryDate!.trim();
        }
        if (patch.isNotEmpty) {
          patch['updated_at'] = now;
          await txn.update(
            'items',
            patch,
            where: 'id = ?',
            whereArgs: [l.itemId],
          );
          final updatedRows = await txn.query(
            'items',
            where: 'id = ?',
            whereArgs: [l.itemId],
            limit: 1,
          );
          if (updatedRows.isNotEmpty) {
            final itemPayload = Map<String, Object?>.from(updatedRows.first)
              ..['id'] = l.itemId
              ..['__qty_changed'] = 0;
            await rec.record(
              entityType: EntityKind.item,
              entityId: '${l.itemId}',
              opType: OpKind.update,
              payload: itemPayload,
            );
          }
        }
      }

      await logActivityTx(
        txn,
        'فاتورة مشتريات #$ref (${lines.length} أصناف) — $total $currency',
        'tx',
        '$txId',
      );
    });

    return txId;
  }

  /// قائمة فواتير المشتريات (الأحدث أولاً).
  Future<List<PurchaseInvoiceSummary>> purchaseInvoices({
    int? supplierId,
    DateTime? from,
    DateTime? to,
    int limit = 100,
  }) async {
    final db = await _db;
    final where = <String>[
      "COALESCE(t.deleted_at, '') = ''",
      "t.doc_kind = 'purchase'",
    ];
    final args = <Object?>[];
    if (supplierId != null) {
      where.add('t.account_id = ?');
      args.add(supplierId);
    }
    if (from != null) {
      final dFrom =
          '${from.year.toString().padLeft(4, '0')}-${from.month.toString().padLeft(2, '0')}-${from.day.toString().padLeft(2, '0')}';
      where.add('substr(t.date, 1, 10) >= ?');
      args.add(dFrom);
    }
    if (to != null) {
      final dTo =
          '${to.year.toString().padLeft(4, '0')}-${to.month.toString().padLeft(2, '0')}-${to.day.toString().padLeft(2, '0')}';
      where.add('substr(t.date, 1, 10) <= ?');
      args.add(dTo);
    }
    final purWs = requireWorkspaceId;
    where.add("COALESCE(NULLIF(TRIM(t.workspace_id), ''), ?) = ?");
    args.addAll([purWs, purWs]);
    final rows = await db.rawQuery(
      '''
      SELECT t.*,
             COALESCE(a.name, '') AS supplier_name,
             COUNT(ti.id) AS line_count,
             COALESCE(SUM(ti.quantity), 0) AS total_qty
      FROM transactions t
      LEFT JOIN accounts a ON a.id = t.account_id
      LEFT JOIN transaction_items ti ON ti.tx_id = t.id
      WHERE ${where.join(' AND ')}
      GROUP BY t.id
      ORDER BY t.date DESC, t.id DESC
      LIMIT ?
      ''',
      [...args, limit],
    );

    final out = <PurchaseInvoiceSummary>[];
    final paidMatch = RegExp(r'\[PURCHASE_PAID:([0-9.]+)\]');
    final modeMatch = RegExp(r'\[PURCHASE_MODE:(cash|credit|partial)\]');
    for (final r in rows) {
      final tx = Tx.fromMap(r);
      final mMode = modeMatch.firstMatch(tx.notes)?.group(1);
      final mode = mMode ??
          (tx.type == OpType.expense || tx.type == OpType.outflow
              ? 'cash'
              : 'credit');
      final mPaid = paidMatch.firstMatch(tx.notes)?.group(1);
      final paid = mode == 'cash'
          ? tx.amount
          : (mode == 'partial' ? (double.tryParse(mPaid ?? '') ?? 0) : 0.0);
      final supName = '${r['supplier_name'] ?? ''}'.trim();
      out.add(PurchaseInvoiceSummary(
        tx: tx,
        supplierName: supName.isNotEmpty ? supName : 'شراء نقدي مباشر',
        lineCount: ((r['line_count'] ?? 0) as num).toInt(),
        totalQuantity: ((r['total_qty'] ?? 0) as num).toDouble(),
        paymentMode: mode,
        paidAmount: paid,
      ));
    }
    return out;
  }

  /// الكميات الأساسية المُرجعة سابقاً من فاتورة مشتريات محددة (لكل صنف).
  Future<Map<int, double>> purchaseReturnUsedBaseQty(int originalTxId) async {
    final db = await _db;
    final ws = requireWorkspaceId;
    final rows = await db.rawQuery('''
      SELECT ti.item_id,
             SUM(ti.quantity * CASE WHEN COALESCE(ti.unit_factor, 1) > 0 THEN ti.unit_factor ELSE 1 END) AS returned_base
      FROM transactions t
      INNER JOIN transaction_items ti ON ti.tx_id = t.id
      WHERE t.doc_kind = 'purchase_return'
        AND COALESCE(NULLIF(TRIM(t.workspace_id), ''), ?) = ?
        AND COALESCE(t.deleted_at, '') = ''
        AND (t.original_tx_id = ? OR t.notes LIKE ?)
      GROUP BY ti.item_id
    ''', [ws, ws, '$originalTxId', '%[ORIG_PUR_TX:$originalTxId]%']);
    final map = <int, double>{};
    for (final r in rows) {
      final iid = (r['item_id'] as num?)?.toInt();
      if (iid != null && iid > 0) {
        map[iid] = ((r['returned_base'] as num?) ?? 0.0).toDouble();
      }
    }
    return map;
  }

  /// إنشاء مرتجع مشتريات للمورد (Purchase Return / Debit Note) ذرياً:
  /// - مرتبط بفاتورة مشتريات أصلية ([originalPurchaseTx]) مع فرض سقف (المشترى − المُرجَع سابقاً)،
  ///   أو مرتجع حر لمورد محدد ([supplierId]).
  /// - يخصم الكميات من المخزن المختار ومن إجمالي الصنف مع منع السالب مطلقاً.
  /// - التسوية المالية:
  ///   * آجل (Debit Note): [OpType.debit] على حساب المورد (أثر +1 يقلّل المديونية المستحقة له).
  ///   * نقدي ([refundCash] == true): [OpType.revenue] (أثر 0 على ذمة المورد، وإيداع نقدي داخل الصندوق المختار `cashbox_moves: in`).
  Future<int> createPurchaseReturn({
    Tx? originalPurchaseTx,
    int? supplierId,
    int? warehouseId,
    int? cashboxId,
    bool refundCash = false,
    required List<InvoiceLine> items,
    String currency = 'YER',
    String reason = '',
    String notes = '',
    DateTime? date,
  }) async {
    _ensureNotVisitMode();
    await _ensureCan('add_tx');
    if (items.isEmpty) {
      throw StateError('أضف صنفاً واحداً على الأقل لمرتجع المشتريات.');
    }

    final effectiveSupplierId = originalPurchaseTx?.accountId ?? supplierId;
    if (!refundCash && effectiveSupplierId == null) {
      throw StateError('اختر المورد لتسجيل مرتجع مشتريات بالخصم من الذمة (Debit Note).');
    }

    final validLines = <InvoiceLine>[];
    for (final l in items) {
      if (l.itemId == null || l.itemId! <= 0) {
        throw StateError('معرّف الصنف غير صالح في سطر مرتجع المشتريات.');
      }
      if (!l.quantity.isFinite || l.quantity <= 0) {
        throw StateError('كمية الإرجاع للصنف «${l.name}» يجب أن تكون أكبر من صفر.');
      }
      if (!l.unitPrice.isFinite || l.unitPrice < 0) {
        throw StateError('سعر الإرجاع للصنف «${l.name}» غير صالح.');
      }
      final factor = l.normalizedUnitFactor;
      if (!factor.isFinite || factor <= 0) {
        throw StateError('معامل الوحدة للصنف «${l.name}» غير صالح.');
      }
      validLines.add(l);
    }

    final effectiveCurrency = (originalPurchaseTx?.currency.trim().isNotEmpty == true)
        ? originalPurchaseTx!.currency.trim()
        : currency.trim();
    final dec = await _decimalsOf(effectiveCurrency);
    final total = Fmt.roundMoney(
      validLines.fold<double>(0.0, (s, l) => s + (l.quantity * l.unitPrice)),
      dec,
    );
    if (total <= 0) {
      throw StateError('إجمالي مرتجع المشتريات يجب أن يكون أكبر من صفر.');
    }

    final db = await _db;
    final me = await activeShiftOperatorUser();
    final retDate = date ?? DateTime.now();
    await _ensureNotAuditLockedDate(retDate);
    if (originalPurchaseTx?.id != null) {
      await _ensureNotAuditLocked(originalPurchaseTx!.id!);
      await _ensureNotAuditLockedDate(originalPurchaseTx.date);
    } else if (originalPurchaseTx != null) {
      await _ensureNotAuditLockedDate(originalPurchaseTx.date);
    }
    final nowDt = DateTime.now();
    final now = nowDt.toIso8601String();
    final st = await settings();
    final autoSync = st['cloudAutoSync'] == '1';
    final syncState = autoSync ? 'pending' : 'local';

    late final int retTxId;
    await db.transaction((txn) async {
      final actorId = me?.id ?? await _effectiveActorUserId(executor: txn);
      final rec = SyncRecorder(
        db: txn,
        deviceId: requireDeviceId,
        workspaceId: requireWorkspaceId,
        userId: actorId,
      );

      // التحقق من سقف الكميات إن كان المرتجع مرتبطاً بفاتورة مشتريات أصلية
      if (originalPurchaseTx != null && originalPurchaseTx.id != null) {
        final origId = originalPurchaseTx.id!;
        final origLinesRows = await txn.query(
          'transaction_items',
          where: 'tx_id = ?',
          whereArgs: [origId],
        );
        if (origLinesRows.isEmpty) {
          throw StateError('الفاتورة الأصلية لا تحتوي على أصناف قابلة للإرجاع.');
        }
        final origBaseByItem = <int, double>{};
        final origNameByItem = <int, String>{};
        for (final r in origLinesRows) {
          final iid = (r['item_id'] as num?)?.toInt();
          if (iid == null || iid <= 0) continue;
          final q = ((r['quantity'] as num?) ?? 0.0).toDouble();
          final fRaw = ((r['unit_factor'] as num?) ?? 1.0).toDouble();
          final f = (fRaw.isFinite && fRaw > 0) ? fRaw : 1.0;
          origBaseByItem[iid] = (origBaseByItem[iid] ?? 0.0) + (q * f);
          origNameByItem[iid] = '${r['name'] ?? ''}'.trim();
        }

        final prevRetRows = await txn.rawQuery('''
          SELECT ti.item_id,
                 SUM(ti.quantity * CASE WHEN COALESCE(ti.unit_factor, 1) > 0 THEN ti.unit_factor ELSE 1 END) AS returned_base
          FROM transactions t
          INNER JOIN transaction_items ti ON ti.tx_id = t.id
          WHERE t.doc_kind = 'purchase_return'
            AND COALESCE(NULLIF(TRIM(t.workspace_id), ''), ?) = ?
            AND COALESCE(t.deleted_at, '') = ''
            AND (t.original_tx_id = ? OR t.notes LIKE ?)
          GROUP BY ti.item_id
        ''', [
          requireWorkspaceId,
          requireWorkspaceId,
          '$origId',
          '%[ORIG_PUR_TX:$origId]%',
        ]);
        final prevReturnedByItem = <int, double>{};
        for (final r in prevRetRows) {
          final iid = (r['item_id'] as num?)?.toInt();
          if (iid != null && iid > 0) {
            prevReturnedByItem[iid] =
                ((r['returned_base'] as num?) ?? 0.0).toDouble();
          }
        }

        final requestedBaseByItem = <int, double>{};
        for (final l in validLines) {
          final iid = l.itemId!;
          requestedBaseByItem[iid] =
              (requestedBaseByItem[iid] ?? 0.0) + l.baseQuantity;
        }
        for (final entry in requestedBaseByItem.entries) {
          final iid = entry.key;
          final reqBase = entry.value;
          final purchasedBase = origBaseByItem[iid];
          if (purchasedBase == null) {
            throw StateError('أحد الأصناف المختارة غير موجود في فاتورة المشتريات الأصلية.');
          }
          final alreadyReturned = prevReturnedByItem[iid] ?? 0.0;
          final remainingBase = purchasedBase - alreadyReturned;
          if (Fmt.moneyGt(reqBase, remainingBase)) {
            final name = origNameByItem[iid] ?? '#$iid';
            throw StateError(
              'كمية الإرجاع للصنف «$name» (${Fmt.qty(reqBase)}) تتجاوز المتاح للإرجاع '
              'من الفاتورة (${Fmt.qty(remainingBase < 0 ? 0 : remainingBase)}).',
            );
          }
        }
      }

      String supplierName = '';
      if (effectiveSupplierId != null) {
        final sRows = await txn.query(
          'accounts',
          columns: ['id', 'name', 'currency'],
          where: "id = ? AND COALESCE(deleted_at, '') = ''",
          whereArgs: [effectiveSupplierId],
          limit: 1,
        );
        if (sRows.isEmpty) {
          throw StateError('حساب المورد غير موجود.');
        }
        supplierName = '${sRows.first['name'] ?? ''}'.trim();
        final supCur = '${sRows.first['currency'] ?? ''}'.trim();
        if (!refundCash &&
            supCur.isNotEmpty &&
            supCur.toUpperCase() != effectiveCurrency.toUpperCase()) {
          throw StateError(
            'عملة مرتجع المشتريات ($effectiveCurrency) لا تطابق عملة المورد «$supplierName» ($supCur).',
          );
        }
      }

      final returnWhId = warehouseId ??
          originalPurchaseTx?.warehouseId ??
          await _resolveDefaultWarehouseIdInTxn(txn);
      final ref = await _nextSequence(txn, 'counter_tx', table: 'transactions');
      final returnShiftId = await ShiftService.ensureOpenShiftIdInTxn(
        txn,
        workspaceId: requireWorkspaceId,
        deviceId: requireDeviceId,
        user: me,
      );

      // إشارات الحسابات المعتمدة في opEffect:
      // - مرتجع آجل للمورد: OpType.debit (أثر +1 يخفض المديونية المستحقة للمورد)
      // - استرداد نقدي: OpType.revenue (أثر 0 على ذمة المورد، وإيداع نقدي داخل الصندوق عبر opGroup == 'inflow')
      final opType = refundCash ? OpType.revenue : OpType.debit;
      final accKind = effectiveSupplierId != null
          ? AccountKind.supplier
          : AccountKind.general;
      final reasonTrim = reason.trim();
      final descParts = <String>[
        if (originalPurchaseTx != null)
          'مرتجع مشتريات من فاتورة #${originalPurchaseTx.reference}'
        else
          'مرتجع مشتريات',
        if (supplierName.isNotEmpty) '— $supplierName',
        if (refundCash) '(استرداد نقدي)' else '(خصم من ذمة المورد)',
      ];
      final metaNotes = [
        if (reasonTrim.isNotEmpty) 'السبب: $reasonTrim',
        if (notes.trim().isNotEmpty) notes.trim(),
        if (originalPurchaseTx?.id != null)
          '[ORIG_PUR_TX:${originalPurchaseTx!.id}]',
        '[PUR_RET_MODE:${refundCash ? 'cash' : 'credit'}]',
      ].join('\n');

      final retRates = await _loadCurrencyRatesInEx(txn);
      final retRate =
          retRates[effectiveCurrency.trim().toUpperCase()] ?? 1.0;
      retTxId = newGlobalId();
      final tx = Tx(
        id: retTxId,
        accountId: effectiveSupplierId,
        accountKind: accKind,
        type: opType,
        amount: total,
        currency: effectiveCurrency,
        rate: retRate,
        description: descParts.join(' '),
        reference: ref,
        notes: metaNotes,
        category: 'مرتجع مشتريات',
        syncState: syncState,
        createdByUserId: me?.id,
        cashierName: me?.name ?? '',
        shiftId: returnShiftId,
        docKind: 'purchase_return',
        deviceId: _deviceId ?? '',
        cashboxId: refundCash ? cashboxId : null,
        warehouseId: returnWhId,
        date: retDate,
        createdAt: nowDt,
        updatedAt: nowDt,
      );
      final txMap = tx.toMap();
      txMap['workspace_id'] = requireWorkspaceId;
      txMap['id'] = retTxId;
      txMap['created_at'] = now;
      txMap['updated_at'] = now;
      if (originalPurchaseTx?.id != null) {
        txMap['original_tx_id'] = '${originalPurchaseTx!.id}';
      }
      await txn.insert('transactions', txMap);

      if (refundCash) {
        final resolvedCbId = await _syncCashboxMoveForTxInTxn(
          txn,
          rec,
          txId: retTxId,
          type: opType,
          amount: total,
          currency: effectiveCurrency,
          rate: retRate,
          explicitCashboxId: cashboxId,
          shiftId: returnShiftId,
          date: retDate,
          description: descParts.join(' '),
          refKind: 'purchase_return',
          actorUserId: actorId,
        );
        if (resolvedCbId != null) txMap['cashbox_id'] = resolvedCbId;
      }

      for (final l in validLines) {
        final factor = l.normalizedUnitFactor;
        final lineTotal = Fmt.roundMoney(l.quantity * l.unitPrice, dec);
        final baseUnitPrice = factor > 1.0001
            ? Fmt.roundMoney(l.unitPrice / factor, dec < 4 ? 4 : dec)
            : l.unitPrice;
        final line = InvoiceLine(
          txId: retTxId,
          itemId: l.itemId,
          name: l.name,
          unit: l.unit,
          quantity: l.quantity,
          unitPrice: l.unitPrice,
          total: lineTotal,
          costPrice: baseUnitPrice,
          costCurrency: effectiveCurrency,
          unitFactor: factor,
        );
        final lm = line.toMap(transactionId: retTxId);
        lm['workspace_id'] = requireWorkspaceId;
        lm['id'] = newGlobalId();
        await txn.insert('transaction_items', lm);

        final moveNote = [
          'مرتجع مشتريات #$ref',
          if (originalPurchaseTx != null)
            '(من فاتورة #${originalPurchaseTx.reference})',
          if (factor > 1.0001)
            '(${Fmt.qty(l.quantity)} ${l.unit} × ${Fmt.qty(factor)})',
          if (reasonTrim.isNotEmpty) '— $reasonTrim',
          '[#pret:$retTxId]',
        ].join(' ');

        // خصم المخزون مع منع الرصيد السالب مطلقاً في المخزن المختار
        await _applyStockMoveInTxn(
          txn,
          rec,
          StockMove(
            itemId: l.itemId!,
            quantity: l.baseQuantity,
            kind: StockKind.purchaseReturn,
            unitPrice: baseUnitPrice,
            accountId: effectiveSupplierId,
            warehouseId: returnWhId,
            date: retDate,
            createdAt: nowDt,
            notes: moveNote,
          ),
          allowNegativeOverride: false,
        );
      }

      final retAffectedItemIds = <int>{
        for (final l in validLines)
          if (l.itemId != null && l.itemId! > 0) l.itemId!,
      };
      if (retAffectedItemIds.isNotEmpty) {
        await _recalculateWacForItemsInTxn(
          txn,
          rec,
          retAffectedItemIds,
          now: now,
        );
      }
      final savedPayload = Map<String, Object?>.from(txMap)
        ..['id'] = retTxId
        ..['items'] = await _lineMaps(txn, retTxId);
      await rec.record(
        entityType: EntityKind.tx,
        entityId: '$retTxId',
        opType: OpKind.create,
        payload: savedPayload,
      );

      await logActivityTx(
        txn,
        'مرتجع مشتريات #$ref (${validLines.length} أصناف) — $total $effectiveCurrency',
        'tx',
        '$retTxId',
      );
    });

    return retTxId;
  }

  // ==================== صلاحية المنتجات (ملاحظة #5) ====================

  /// يعيد فقط المنتجات التي لها تاريخ صلاحية محدد ومنتهية أو قريبة الانتهاء خلال [withinDays] يوماً.
  Future<List<ExpiryAlert>> itemExpiryAlerts({int withinDays = 30}) async {
    final list = await items();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final alerts = <ExpiryAlert>[];
    for (final it in list) {
      final exp = it.parsedExpiryDate;
      if (exp == null) continue;
      final expDay = DateTime(exp.year, exp.month, exp.day);
      final diff = expDay.difference(today).inDays;
      if (diff <= withinDays) {
        alerts.add(ExpiryAlert(
          item: it,
          expiryDate: expDay,
          daysRemaining: diff,
        ));
      }
    }
    alerts.sort((a, b) => a.daysRemaining.compareTo(b.daysRemaining));
    return alerts;
  }

  /// فحص المنتجات ذات الصلاحية المنتهية/القريبة وإصدار إشعار داخلي واحد يومياً دون تكرار مزعج.
  Future<int> scanAndNotifyExpiringItems({int withinDays = 30}) async {
    final alerts = await itemExpiryAlerts(withinDays: withinDays);
    if (alerts.isEmpty) return 0;
    final st = await settings();
    final now = DateTime.now();
    final todayStr =
        '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
    var count = 0;
    for (final al in alerts.take(10)) {
      if (al.item.id == null) continue;
      final dedupKey = 'expiry_notif_${al.item.id}';
      final lastTag = st[dedupKey] ?? '';
      final currentTag = al.isExpired ? 'expired:$todayStr' : 'soon:$todayStr';
      if (lastTag == currentTag) continue;
      final expFmt =
          '${al.expiryDate.year}-${al.expiryDate.month.toString().padLeft(2, '0')}-${al.expiryDate.day.toString().padLeft(2, '0')}';
      await notify(
        title: al.isExpired
            ? '⚠️ منتج منتهي الصلاحية: ${al.item.name}'
            : '⏳ قريب انتهاء الصلاحية: ${al.item.name}',
        body: al.isExpired
            ? 'انتهت الصلاحية بتاريخ $expFmt (منذ ${al.daysRemaining.abs()} يوم).'
            : (al.daysRemaining == 0
                ? 'تنتهي الصلاحية اليوم ($expFmt).'
                : 'تبقى ${al.daysRemaining} يوم على انتهاء الصلاحية ($expFmt).'),
        kind: 'warning',
        entityType: 'item',
        entityId: '${al.item.id}',
      );
      await setSetting(dedupKey, currentTag);
      count++;
    }
    return count;
  }

  // ==================== التنبيهات والتذكيرات اليدوية (ملاحظة #6) ====================

  Future<List<Reminder>> reminders({
    int? accountId,
    String? status,
    String query = '',
    int limit = 200,
  }) async {
    final db = await _db;
    final where = <String>["COALESCE(deleted_at, '') = ''"];
    final args = <Object?>[];
    if (accountId != null) {
      where.add('account_id = ?');
      args.add(accountId);
    }
    if (status != null && status.isNotEmpty) {
      where.add('status = ?');
      args.add(status);
    }
    if (query.trim().isNotEmpty) {
      final like = '%${query.trim()}%';
      where.add('(title LIKE ? OR note LIKE ?)');
      args.addAll([like, like]);
    }
    final rows = await db.query(
      'reminders',
      where: where.join(' AND '),
      whereArgs: args,
      orderBy:
          "CASE WHEN status = 'pending' THEN 0 ELSE 1 END, due_at ASC, id DESC",
      limit: limit,
    );
    return rows.map(Reminder.fromMap).toList();
  }

  Future<int> pendingRemindersCount({int? accountId}) async {
    final db = await _db;
    final where = <String>[
      "COALESCE(deleted_at, '') = ''",
      "status = 'pending'",
      if (accountId != null) 'account_id = ?',
    ];
    final r = await db.rawQuery(
      'SELECT COUNT(*) c FROM reminders WHERE ${where.join(' AND ')}',
      accountId != null ? [accountId] : null,
    );
    return (r.first['c'] as num?)?.toInt() ?? 0;
  }

  Future<int> saveReminder(Reminder r) async {
    await _ensureCan(r.id == null ? 'add_tx' : 'edit_tx');
    if (r.title.trim().isEmpty) {
      throw StateError('أدخل عنوان التذكير.');
    }
    final db = await _db;
    final now = DateTime.now().toIso8601String();
    late final int id;
    await db.transaction((txn) async {
      final rec = await newRecorder(txn);
      final map = r.toMap();
      map['workspace_id'] = requireWorkspaceId;
      map['updated_at'] = now;
      if (r.id == null) {
        id = newGlobalId();
        map['id'] = id;
        map['created_at'] = now;
        await txn.insert('reminders', map);
        await rec.record(
          entityType: EntityKind.reminder,
          entityId: '$id',
          opType: OpKind.create,
          payload: map,
        );
      } else {
        id = r.id!;
        await txn.update('reminders', map, where: 'id = ?', whereArgs: [id]);
        await rec.record(
          entityType: EntityKind.reminder,
          entityId: '$id',
          opType: OpKind.update,
          payload: Map<String, Object?>.from(map)..['id'] = id,
        );
      }
    });
    return id;
  }

  Future<void> toggleReminderDone(Reminder r) async {
    if (r.id == null) return;
    await _ensureCan('add_tx');
    final nowDt = DateTime.now();
    final now = nowDt.toIso8601String();
    final nextStatus = r.isDone ? 'pending' : 'done';
    final db = await _db;
    await db.transaction((txn) async {
      final rec = await newRecorder(txn);
      await txn.update(
        'reminders',
        {
          'status': nextStatus,
          if (nextStatus == 'pending') 'notified_at': '',
          'updated_at': now,
        },
        where: 'id = ?',
        whereArgs: [r.id],
      );
      final rows = await txn.query('reminders', where: 'id = ?', whereArgs: [r.id], limit: 1);
      if (rows.isNotEmpty) {
        await rec.record(
          entityType: EntityKind.reminder,
          entityId: '${r.id}',
          opType: OpKind.update,
          payload: rows.first,
        );
      }

      // إذا كان التذكير متكرراً وتم إنجازه، ننشئ الموعد القادم تلقائياً.
      if (nextStatus == 'done' && r.repeatRule.isNotEmpty) {
        DateTime? nextDue;
        if (r.repeatRule == 'daily') {
          nextDue = r.dueAt.add(const Duration(days: 1));
        } else if (r.repeatRule == 'weekly') {
          nextDue = r.dueAt.add(const Duration(days: 7));
        } else if (r.repeatRule == 'monthly') {
          final nm = r.dueAt.month == 12 ? 1 : r.dueAt.month + 1;
          final ny = r.dueAt.month == 12 ? r.dueAt.year + 1 : r.dueAt.year;
          final maxD = DateTime(ny, nm + 1, 0).day;
          nextDue = DateTime(
            ny,
            nm,
            r.dueAt.day > maxD ? maxD : r.dueAt.day,
            r.dueAt.hour,
            r.dueAt.minute,
          );
        }
        if (nextDue != null) {
          final nextId = newGlobalId();
          final nextRem = Reminder(
            id: nextId,
            accountId: r.accountId,
            title: r.title,
            note: r.note,
            dueAt: nextDue,
            repeatRule: r.repeatRule,
            status: 'pending',
            notifyLocally: r.notifyLocally,
            createdByUserId: r.createdByUserId,
            createdAt: nowDt,
            updatedAt: nowDt,
          );
          final nMap = nextRem.toMap()
            ..['workspace_id'] = requireWorkspaceId
            ..['id'] = nextId;
          await txn.insert('reminders', nMap);
          await rec.record(
            entityType: EntityKind.reminder,
            entityId: '$nextId',
            opType: OpKind.create,
            payload: nMap,
            explicitTime: nowDt.add(const Duration(milliseconds: 1)),
          );
        }
      }
    });
  }

  Future<void> deleteReminder(int id) async {
    await _ensureCan('delete_tx');
    final db = await _db;
    final now = DateTime.now().toIso8601String();
    await db.transaction((txn) async {
      final rows = await txn.query('reminders', where: 'id = ?', whereArgs: [id], limit: 1);
      if (rows.isEmpty) return;
      await txn.update(
        'reminders',
        {'deleted_at': now, 'updated_at': now},
        where: 'id = ?',
        whereArgs: [id],
      );
      final rec = await newRecorder(txn);
      await rec.record(
        entityType: EntityKind.reminder,
        entityId: '$id',
        opType: OpKind.delete_,
        payload: {...rows.first, 'deleted_at': now, 'updated_at': now},
      );
    });
  }

  /// فحص التذكيرات المستحقة محلياً وإصدار إشعار داخلي لمرة واحدة لكل موعد مستحق.
  Future<int> scanAndNotifyDueReminders() async {
    final db = await _db;
    final cutoff = DateTime.now().toIso8601String();
    final rows = await db.query(
      'reminders',
      where:
          "COALESCE(deleted_at, '') = '' AND status = 'pending' AND notify_locally = 1 AND COALESCE(notified_at, '') = '' AND due_at <= ?",
      whereArgs: [cutoff],
      orderBy: 'due_at ASC',
      limit: 15,
    );
    if (rows.isEmpty) return 0;
    final accRows = await db.query(
      'accounts',
      columns: ['id', 'name'],
      where: "COALESCE(deleted_at, '') = ''",
    );
    final accNames = {
      for (final a in accRows)
        if (a['id'] is int) a['id'] as int: '${a['name'] ?? ''}'.trim(),
    };
    final now = DateTime.now().toIso8601String();
    var count = 0;
    for (final row in rows) {
      final r = Reminder.fromMap(row);
      if (r.id == null) continue;
      final accName = r.accountId != null ? (accNames[r.accountId!] ?? '') : '';
      final bodyParts = <String>[
        if (accName.isNotEmpty) 'الحساب: $accName',
        if (r.note.trim().isNotEmpty) r.note.trim(),
      ];
      await notify(
        title: '⏰ تذكير مستحق: ${r.title}',
        body: bodyParts.isEmpty ? 'حان موعد التذكير المجدول.' : bodyParts.join(' — '),
        kind: 'warning',
        entityType: r.accountId != null ? 'account' : 'reminder',
        entityId: '${r.accountId ?? r.id}',
      );
      await db.update(
        'reminders',
        {'notified_at': now},
        where: 'id = ?',
        whereArgs: [r.id],
      );
      count++;
    }
    return count;
  }

  /// عدّاد رقم الطلب اليومي للمطعم (مستقل تماماً عن عداد الفواتير الرسمي وبدون لمس `_nextSequence`).
  /// يُصفَّر تلقائياً إلى 1 كل يوم جديد وفقاً للتاريخ المحلي.
  Future<({int number, String dateKey})> nextDailyRestaurantOrderNumber({
    DateTime? now,
  }) async {
    final effectiveNow = now ?? DateTime.now();
    final db = await _db;
    return db.transaction((txn) async {
      final rows = await txn.query(
        'settings',
        columns: ['key', 'value'],
        where: 'key IN (?, ?)',
        whereArgs: [
          kSettingRestaurantDailyOrderDate,
          kSettingRestaurantDailyOrderSeq,
        ],
      );
      final map = <String, String>{
        for (final r in rows) '${r['key'] ?? ''}': '${r['value'] ?? ''}',
      };
      final lastDate = (map[kSettingRestaurantDailyOrderDate] ?? '').trim();
      final currentCount =
          int.tryParse((map[kSettingRestaurantDailyOrderSeq] ?? '').trim()) ?? 0;
      final res = nextDailyOrderNumber(
        currentCount: currentCount,
        lastDate: lastDate,
        now: effectiveNow,
      );
      await txn.insert(
        'settings',
        {'key': kSettingRestaurantDailyOrderDate, 'value': res.dateKey},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      await txn.insert(
        'settings',
        {'key': kSettingRestaurantDailyOrderSeq, 'value': '${res.number}'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      return res;
    });
  }

  /// التراجع الآمن عن رقم طلب يومي مُخصَّص عند فشل حفظ الفاتورة قبل إتمام المعاملة.
  /// لا يُنقص العداد إلا إذا تطابق [dateKey] حرفياً وتطابق العداد الحالي مع [allocatedNumber].
  Future<void> rollbackDailyRestaurantOrderNumber({
    required int allocatedNumber,
    required String dateKey,
  }) async {
    if (allocatedNumber <= 0 || dateKey.trim().isEmpty) return;
    final db = await _db;
    await db.transaction((txn) async {
      final rows = await txn.query(
        'settings',
        columns: ['key', 'value'],
        where: 'key IN (?, ?)',
        whereArgs: [
          kSettingRestaurantDailyOrderDate,
          kSettingRestaurantDailyOrderSeq,
        ],
      );
      final map = <String, String>{
        for (final r in rows) '${r['key'] ?? ''}': '${r['value'] ?? ''}',
      };
      final currentDate = (map[kSettingRestaurantDailyOrderDate] ?? '').trim();
      final currentCount =
          int.tryParse((map[kSettingRestaurantDailyOrderSeq] ?? '').trim()) ?? 0;
      if (currentDate != dateKey || currentCount != allocatedNumber) return;
      final rolledBack = (currentCount - 1).clamp(0, currentCount);
      await txn.insert(
        'settings',
        {'key': kSettingRestaurantDailyOrderSeq, 'value': '$rolledBack'},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    });
  }

  /// إحصاء فعلي سريع لعدد طلبات المطعم لليوم عبر استعلام SQLite مباشر
  /// مستفيداً من فهرس `idx_tx_date` بدون قيد `recentTxProvider` (12 صفاً).
  Future<int> countTodayRestaurantOrders(DateTime day) async {
    final db = await _db;
    final ws = requireWorkspaceId;
    final start = DateTime(day.year, day.month, day.day);
    final nextDay = DateTime(day.year, day.month, day.day + 1);
    final rows = await db.rawQuery(
      '''
      SELECT COUNT(*) AS cnt
      FROM transactions
      WHERE COALESCE(NULLIF(TRIM(workspace_id), ''), ?) = ?
        AND COALESCE(deleted_at, '') = ''
        AND COALESCE(status, 'done') NOT IN ('void', 'cancelled')
        AND date >= ?
        AND date < ?
        AND COALESCE(doc_kind, '') NOT IN ('purchase', 'purchase_payment', 'purchase_return', 'sale_payment')
        AND TRIM(COALESCE(description, '')) NOT LIKE 'دفعة مقدمة من فاتورة%'
        AND TRIM(COALESCE(description, '')) NOT LIKE 'مرتجع %'
        AND COALESCE(category, '') != 'مرتجع مبيعات'
        AND TRIM(COALESCE(original_tx_id, '')) = ''
        AND COALESCE(notes, '') NOT LIKE '%[ORIG_TX:%'
        AND (
          type = 'revenue'
          OR (type = 'debit' AND COALESCE(account_kind, 'customer') != 'supplier')
        )
      ''',
      [ws, ws, start.toIso8601String(), nextDay.toIso8601String()],
    );
    if (rows.isEmpty) return 0;
    final raw = rows.first['cnt'];
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return int.tryParse('${raw ?? 0}') ?? 0;
  }
}
