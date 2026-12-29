// حارس الكتابة السحابية الذري (Anti-Overwrite + Bounds + Wipe Circuit Breaker).
// يمنع أي جهاز قديم أو ناقص المزامنة أو بلا جدول عملات من طمس نسخة سحابية غنية،
// ويضبط حدود الأرقام المالية لضمان تطابق بصمات اللقطات عبر المنصات،
// ويوفّر قاطع أمان ضد موجات الحذف الجماعي السريع (__wipe).
library;

class CloudDatasetCounts {
  final int accounts;
  final int transactions;
  final int vouchers;
  final int items;
  final int currencies;
  final int cashboxMoves;
  final int operations;

  const CloudDatasetCounts({
    this.accounts = 0,
    this.transactions = 0,
    this.vouchers = 0,
    this.items = 0,
    this.currencies = 0,
    this.cashboxMoves = 0,
    this.operations = 0,
  });

  int get coreRecords =>
      accounts + transactions + vouchers + items + operations;

  bool get isEmpty =>
      accounts == 0 && transactions == 0 && vouchers == 0 && items == 0;

  static int _len(Object? v) {
    if (v is List) return v.length;
    if (v is num) return v.toInt() < 0 ? 0 : v.toInt();
    return 0;
  }

  factory CloudDatasetCounts.fromDataMap(Map<Object?, Object?>? data) {
    if (data == null || data.isEmpty) return const CloudDatasetCounts();
    return CloudDatasetCounts(
      accounts: _len(data['accounts']),
      transactions: _len(data['transactions']),
      vouchers: _len(data['vouchers']),
      items: _len(data['items']),
      currencies: _len(data['currencies']),
      cashboxMoves: _len(data['cashbox_moves']),
      operations: _len(data['operations']),
    );
  }

  factory CloudDatasetCounts.fromCountsMap(Map<Object?, Object?>? counts) =>
      CloudDatasetCounts.fromDataMap(counts);
}

class CloudWriteDecision {
  final bool allowed;
  final String reasonCode;
  final String message;

  const CloudWriteDecision.allow()
      : allowed = true,
        reasonCode = 'ok',
        message = '';

  const CloudWriteDecision.block(this.reasonCode, this.message)
      : allowed = false;
}

class CloudWriteGuard {
  const CloudWriteGuard._();

  /// أقصى حد منطقي للأرقام المالية/الائتمانية لتفادي قيم فلكية (مثل 2e+19)
  /// تتجاوز INT64_MAX وتكسر بصمات اللقطات بين Dart والأنظمة الخارجية.
  static const double kMaxSafeFinancialValue = 1e12;
  static const int kInt64Max = 9223372036854775807;
  static const int kInt64Min = -9223372036854775808;

  /// تقييد الرقم الصحيح المُحوَّل من double لنطاق 64-بت الآمن حتمياً عبر المنصات.
  static int clampCanonicalInt(double v) {
    if (!v.isFinite) return 0;
    if (v >= kInt64Max.toDouble()) return kInt64Max;
    if (v <= kInt64Min.toDouble()) return kInt64Min;
    return v.toInt();
  }

  /// تنظيف حد ائتماني/مبلغ من القيم الفلكية أو غير المحدودة.
  static double sanitizeFinancialLimit(num? value, {double fallback = 0}) {
    if (value == null) return fallback;
    final d = value.toDouble();
    if (!d.isFinite || d < 0) return fallback;
    if (d > kMaxSafeFinancialValue) return kMaxSafeFinancialValue;
    return d;
  }

  /// فحص أمان إلزامي قبل الكتابة فوق backup.json أو snapshot.json أو snapshot_gz.json.
  static CloudWriteDecision evaluateOverwriteGuard({
    required CloudDatasetCounts local,
    required CloudDatasetCounts remote,
    int localBuild = 0,
    int remoteBuild = 0,
    bool force = false,
    bool remoteAuthDenied = false,
    bool isGuestOrStandalone = false,
    bool isOwnerAuthenticated = true,
    bool isHydratedVerified = true,
  }) {
    if (isGuestOrStandalone) {
      return const CloudWriteDecision.block(
        'guest_mode_write_blocked',
        'الاستخدام بدون حساب محلي بالكامل — ممنوع الرفع فوق بيانات منشأة سحابية قائمة.',
      );
    }

    if (remoteAuthDenied) {
      return const CloudWriteDecision.block(
        'remote_auth_denied',
        'تم حظر الرفع السحابي لأن السحابة رفضت التحقق من الصلاحية (401/403).',
      );
    }

    if (!isOwnerAuthenticated && remote.coreRecords > 0) {
      return const CloudWriteDecision.block(
        'owner_auth_required',
        'يلزم توثيق حساب المالك قبل الكتابة فوق بيانات المنشأة في السحابة.',
      );
    }

    if (!isHydratedVerified && remote.coreRecords > 0 && !force) {
      return const CloudWriteDecision.block(
        'workspace_not_hydrated',
        'لم يكتمل تحميل والتحقق من بيانات المنشأة بعد — تم حظر الرفع لحماية السحابة.',
      );
    }

    if (local.coreRecords == 0 && remote.coreRecords > 0) {
      return const CloudWriteDecision.block(
        'empty_over_populated',
        'تم منع الكتابة فوق نسخة سحابية تحتوي بيانات بحالة محلية فارغة.',
      );
    }

    if (local.currencies == 0 && remote.currencies > 0 && !force) {
      return const CloudWriteDecision.block(
        'missing_currencies',
        'تم منع رفع نسخة بدون جدول العملات فوق نسخة سحابية معتمدة العملات.',
      );
    }

    if (!force && remote.coreRecords > 0) {
      if (localBuild > 0 && remoteBuild > localBuild) {
        return const CloudWriteDecision.block(
          'older_app_build',
          'تم منع إصدار أقدم من الكتابة فوق نسخة سحابية أنشأها إصدار أحدث.',
        );
      }

      if (remote.accounts >= 5 && local.accounts < (remote.accounts * 0.5).floor()) {
        return const CloudWriteDecision.block(
          'accounts_sharp_drop',
          'تم حظر الرفع بسبب هبوط حاد في عدد الحسابات مقارنة بالسحابة.',
        );
      }

      if (remote.transactions >= 10 &&
          local.transactions < (remote.transactions * 0.5).floor()) {
        return const CloudWriteDecision.block(
          'transactions_sharp_drop',
          'تم حظر الرفع بسبب هبوط حاد في عدد العمليات مقارنة بالسحابة.',
        );
      }

      if (remote.coreRecords >= 20 &&
          local.coreRecords < (remote.coreRecords * 0.5).floor()) {
        return const CloudWriteDecision.block(
          'records_sharp_drop',
          'تم حظر الرفع بسبب هبوط حاد في إجمالي السجلات مقارنة بالسحابة.',
        );
      }
    }

    return const CloudWriteDecision.allow();
  }

  /// حارس إلزامي قبل استعادة أي نسخة احتياطية فوق منشأة مرتبطة بالسحابة.
  /// يمنع استعادة نسخة فارغة أو ناقصة أو بدون عملات أو أقدم من السحابة بصمت.
  static CloudWriteDecision evaluatePreRestoreGuard({
    required CloudDatasetCounts backup,
    required CloudDatasetCounts cloud,
    DateTime? backupLastTx,
    DateTime? cloudLastTx,
    bool confirmedOutdated = false,
    bool isOwnerAuthenticated = false,
  }) {
    if (cloud.coreRecords == 0) {
      return const CloudWriteDecision.allow();
    }
    if (backup.coreRecords == 0) {
      return const CloudWriteDecision.block(
        'restore_empty_over_cloud',
        'النسخة المحددة فارغة بينما توجد بيانات قائمة في السحابة — تم منع الاستعادة.',
      );
    }
    if (cloud.currencies > 0 && backup.currencies == 0) {
      return const CloudWriteDecision.block(
        'restore_missing_currencies',
        'النسخة المحددة تفتقد جدول العملات بينما السحابة تحتوي عملات معتمدة — تم منع الاستعادة.',
      );
    }
    final sharpAccountsDrop = cloud.accounts >= 5 &&
        backup.accounts < (cloud.accounts * 0.5).floor();
    final sharpTxDrop = cloud.transactions >= 10 &&
        backup.transactions < (cloud.transactions * 0.5).floor();
    if ((sharpAccountsDrop || sharpTxDrop) &&
        !(isOwnerAuthenticated && confirmedOutdated)) {
      return const CloudWriteDecision.block(
        'restore_incomplete_over_cloud',
        'النسخة المحددة ناقصة مقارنة ببيانات السحابة — افتحها للمعاينة المعزولة أو أكّد الاستبدال بحساب المالك الموثّق.',
      );
    }
    if (cloudLastTx != null &&
        backupLastTx != null &&
        backupLastTx.isBefore(cloudLastTx) &&
        !confirmedOutdated) {
      return const CloudWriteDecision.block(
        'restore_older_than_cloud',
        'تاريخ آخر عملية في النسخة أقدم من السحابة — يلزم تأكيد صريح قبل الاستبدال.',
      );
    }
    return const CloudWriteDecision.allow();
  }

  /// قاطع أمان ضد موجات الحذف الجماعي السريع (__wipe / delete_).
  /// يُعيد true إذا تجاوزت عمليات الحذف السقف المسموح داخل النافذة الزمنية.
  static bool isWipeBurstBlocked({
    required int deleteCountInWindow,
    required bool isAuthorizedOwner,
    int maxMemberDeletesPerWindow = 5,
    int maxAutoWipePerWindow = 10,
  }) {
    if (deleteCountInWindow <= 0) return false;
    if (!isAuthorizedOwner && deleteCountInWindow > maxMemberDeletesPerWindow) {
      return true;
    }
    if (deleteCountInWindow > maxAutoWipePerWindow) {
      return true;
    }
    return false;
  }
}
