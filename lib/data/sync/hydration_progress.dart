// آلة حالة تحميل والتحقق من بيانات المنشأة (Hydration State Machine)
// ومراقب التقدم الحقيقي لتسجيل دخول المالك وانضمام العضو الجديد.
library;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../repository.dart';

import '../../core/diagnostic_logger.dart';
/// حالة جاهزية بيانات المنشأة محلياً قبل السماح بأي كتابة عكسية للسحابة.
enum WorkspaceHydrationStatus {
  notHydrated('not_hydrated'),
  hydrating('hydrating'),
  hydratedVerified('hydrated_verified');

  const WorkspaceHydrationStatus(this.code);
  final String code;

  static WorkspaceHydrationStatus fromCode(String? raw) {
    final v = (raw ?? '').trim().toLowerCase();
    return switch (v) {
      'hydrating' => WorkspaceHydrationStatus.hydrating,
      'hydrated_verified' => WorkspaceHydrationStatus.hydratedVerified,
      'not_hydrated' => WorkspaceHydrationStatus.notHydrated,
      _ => WorkspaceHydrationStatus.notHydrated,
    };
  }
}

/// مراحل تقدم تحميل بيانات المنشأة (مشتركة بين تسجيل دخول المالك وانضمام العضو).
enum HydrationPhase {
  idle,
  authenticated,
  checkingCloud,
  downloadingSnapshot,
  verifyingIntegrity,
  applyingLocalDb,
  syncingDelta,
  verified,
  failed,
}

/// حالة غير قابلة للتعديل تمثل نسبة التقدم الحقيقية ورسالة الإفصاح للمستخدم.
@immutable
class HydrationProgressState {
  final HydrationPhase phase;
  final int percent;
  final String headline;
  final String detail;
  final bool isMemberFlow;
  final int bytesReceived;
  final int bytesTotal;
  final String countsSummary;
  final String error;
  final bool canRetry;

  const HydrationProgressState({
    required this.phase,
    required this.percent,
    required this.headline,
    this.detail = '',
    this.isMemberFlow = false,
    this.bytesReceived = 0,
    this.bytesTotal = 0,
    this.countsSummary = '',
    this.error = '',
    this.canRetry = true,
  });

  factory HydrationProgressState.initial({bool isMemberFlow = false}) =>
      HydrationProgressState(
        phase: HydrationPhase.authenticated,
        percent: 8,
        isMemberFlow: isMemberFlow,
        headline: isMemberFlow
            ? 'تم التحقق والانضمام بنجاح'
            : 'تم تسجيل الدخول بنجاح',
        detail: 'جاري تجهيز اتصال السحابة وبيانات المنشأة...',
      );

  bool get isTerminal =>
      phase == HydrationPhase.verified || phase == HydrationPhase.failed;

  bool get isBusy => !isTerminal && phase != HydrationPhase.idle;

  HydrationProgressState copyWith({
    HydrationPhase? phase,
    int? percent,
    String? headline,
    String? detail,
    bool? isMemberFlow,
    int? bytesReceived,
    int? bytesTotal,
    String? countsSummary,
    String? error,
    bool? canRetry,
  }) {
    return HydrationProgressState(
      phase: phase ?? this.phase,
      percent: (percent ?? this.percent).clamp(0, 100),
      headline: headline ?? this.headline,
      detail: detail ?? this.detail,
      isMemberFlow: isMemberFlow ?? this.isMemberFlow,
      bytesReceived: bytesReceived ?? this.bytesReceived,
      bytesTotal: bytesTotal ?? this.bytesTotal,
      countsSummary: countsSummary ?? this.countsSummary,
      error: error ?? this.error,
      canRetry: canRetry ?? this.canRetry,
    );
  }
}

typedef HydrationProgressCallback = void Function(HydrationProgressState state);

/// متحكم خفيف يبث تحديثات التقدم الحقيقية لنافذة تحميل بيانات المنشأة.
class HydrationProgressController extends ValueNotifier<HydrationProgressState> {
  HydrationProgressController({bool isMemberFlow = false})
      : super(HydrationProgressState.initial(isMemberFlow: isMemberFlow));

  bool get isMemberFlow => value.isMemberFlow;

  void emit(HydrationProgressState next) {
    final safePct = next.percent.clamp(0, 100);
    // منع تراجع العداد المئوي داخل نفس دورة التحميل إلا عند الفشل أو البدء من جديد.
    final monotonicPct =
        (next.phase != HydrationPhase.failed &&
                next.phase != HydrationPhase.authenticated &&
                value.phase != HydrationPhase.failed &&
                safePct < value.percent)
            ? value.percent
            : safePct;
    value = next.copyWith(percent: monotonicPct);
  }

  void setAuthenticated({String? detail}) {
    value = HydrationProgressState.initial(isMemberFlow: isMemberFlow).copyWith(
      detail: detail ?? 'جاري تجهيز اتصال السحابة وبيانات المنشأة...',
    );
  }

  void setCheckingCloud({String detail = 'جاري فحص بيانات المنشأة والصلاحيات في السحابة...'}) {
    emit(value.copyWith(
      phase: HydrationPhase.checkingCloud,
      percent: 18,
      headline: isMemberFlow
          ? 'تم التحقق والانضمام بنجاح'
          : 'تم تسجيل الدخول بنجاح',
      detail: detail,
      error: '',
    ));
  }

  void setDownloading({
    int percent = 40,
    int bytesReceived = 0,
    int bytesTotal = 0,
    String detail = 'جاري تحميل بيانات المنشأة من السحابة...',
  }) {
    emit(value.copyWith(
      phase: HydrationPhase.downloadingSnapshot,
      percent: percent.clamp(20, 58),
      bytesReceived: bytesReceived,
      bytesTotal: bytesTotal,
      detail: detail,
      error: '',
    ));
  }

  void setVerifying({
    String detail = 'جاري التحقق من سلامة البصمة المحاسبية وجدول العملات...',
  }) {
    emit(value.copyWith(
      phase: HydrationPhase.verifyingIntegrity,
      percent: 64,
      detail: detail,
      error: '',
    ));
  }

  void setApplying({
    int percent = 78,
    String countsSummary = '',
    String detail = 'جاري حفظ بيانات المنشأة في قاعدة البيانات المحلية المعزولة...',
  }) {
    emit(value.copyWith(
      phase: HydrationPhase.applyingLocalDb,
      percent: percent.clamp(68, 86),
      countsSummary: countsSummary.isNotEmpty ? countsSummary : value.countsSummary,
      detail: detail,
      error: '',
    ));
  }

  void setSyncingDelta({
    int percent = 92,
    String detail = 'جاري استيراد ومطابقة أحدث العمليات...',
  }) {
    emit(value.copyWith(
      phase: HydrationPhase.syncingDelta,
      percent: percent.clamp(87, 98),
      detail: detail,
      error: '',
    ));
  }

  void setVerified({
    String countsSummary = '',
    String detail = 'تم تحميل والتحقق من جميع بيانات المنشأة بنجاح.',
  }) {
    value = value.copyWith(
      phase: HydrationPhase.verified,
      percent: 100,
      headline: isMemberFlow
          ? 'اكتمل انضمامك وجلب البيانات'
          : 'اكتمل تحميل بيانات المنشأة',
      detail: detail,
      countsSummary: countsSummary.isNotEmpty ? countsSummary : value.countsSummary,
      error: '',
    );
  }

  void setFailed({
    required String message,
    bool canRetry = true,
  }) {
    value = value.copyWith(
      phase: HydrationPhase.failed,
      headline: 'تعذّر إكمال تحميل بيانات المنشأة',
      detail: message,
      error: message,
      canRetry: canRetry,
    );
  }

  /// بناء ملخص عربي قصير لعدد السجلات الفعلية المستوردة من اللقطة.
  static String formatCountsSummary(Map<Object?, Object?>? data) {
    if (data == null || data.isEmpty) return '';
    int countOf(String key) {
      final v = data[key];
      if (v is List) return v.length;
      if (v is num) return v.toInt() < 0 ? 0 : v.toInt();
      return 0;
    }

    final acc = countOf('accounts');
    final tx = countOf('transactions');
    final items = countOf('items');
    final cur = countOf('currencies');
    final parts = <String>[
      if (acc > 0) '$acc حساب',
      if (tx > 0) '$tx عملية',
      if (items > 0) '$items صنف',
      if (cur > 0) '$cur عملات',
    ];
    return parts.join(' · ');
  }
}

/// تخزين مستديم لحالة اكتمال تحميل المنشأة (`NOT_HYDRATED -> HYDRATING -> HYDRATED_VERIFIED`).
class HydrationStateStore {
  const HydrationStateStore._();

  static const String kSettingKey = 'sync.hydrationState';
  static const String kPrefPrefix = 'nexora.hydration.state.v1.';

  static String _prefKey(String workspaceId) =>
      '$kPrefPrefix${workspaceId.trim().isEmpty ? "default" : workspaceId.trim()}';

  /// يقرأ الحالة المحفوظة صراحةً للمنشأة؛ يُعيد `null` إن كانت منشأة قديمة قبل الترقية.
  static Future<WorkspaceHydrationStatus?> readExplicitState(
    Repo repo, {
    required String workspaceId,
  }) async {
    final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
    try {
      final st = await repo.settings();
      final fromDb = (st[kSettingKey] ?? '').trim();
      if (fromDb.isNotEmpty) {
        return WorkspaceHydrationStatus.fromCode(fromDb);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('hydration_progress.L281', e, stackTrace: st);
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final fromPrefs = (prefs.getString(_prefKey(ws)) ?? '').trim();
      if (fromPrefs.isNotEmpty) {
        return WorkspaceHydrationStatus.fromCode(fromPrefs);
      }
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('hydration_progress.L288', e, stackTrace: st);
    }
    return null;
  }

  /// هل المنشأة موثّقة وجاهزة للكتابة السحابية؟
  /// - إن وُجدت حالة صريحة: لا يُسمح إلا عند `hydratedVerified`.
  /// - إن لم توجد حالة (ترقية قديمة): يُسمح فقط إن كانت القاعدة غير فارغة وبها عملات.
  static Future<bool> isWriteSafeHydrated(
    Repo repo, {
    required String workspaceId,
    required int localCoreRecords,
    required int localCurrencies,
  }) async {
    final explicit = await readExplicitState(repo, workspaceId: workspaceId);
    if (explicit != null) {
      return explicit == WorkspaceHydrationStatus.hydratedVerified;
    }
    return localCoreRecords > 0 && localCurrencies > 0;
  }

  static Future<void> setState(
    Repo repo, {
    required String workspaceId,
    required WorkspaceHydrationStatus status,
  }) async {
    final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
    try {
      await repo.setSetting(kSettingKey, status.code);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('hydration_progress.L316', e, stackTrace: st);
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefKey(ws), status.code);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('hydration_progress.L320', e, stackTrace: st);
    }
  }

  static Future<void> markHydrating(Repo repo, {required String workspaceId}) =>
      setState(
        repo,
        workspaceId: workspaceId,
        status: WorkspaceHydrationStatus.hydrating,
      );

  static Future<void> markVerified(Repo repo, {required String workspaceId}) =>
      setState(
        repo,
        workspaceId: workspaceId,
        status: WorkspaceHydrationStatus.hydratedVerified,
      );

  static Future<void> clearState(Repo repo, {required String workspaceId}) async {
    final ws = workspaceId.trim().isEmpty ? 'default' : workspaceId.trim();
    try {
      await repo.setSetting(kSettingKey, WorkspaceHydrationStatus.notHydrated.code);
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('hydration_progress.L341', e, stackTrace: st);
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_prefKey(ws));
    } catch (e, st) {
      DiagnosticLogger.instance.recordError('hydration_progress.L345', e, stackTrace: st);
    }
  }
}
