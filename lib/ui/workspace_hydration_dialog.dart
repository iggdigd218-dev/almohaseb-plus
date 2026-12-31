// نافذة تقدم أنيقة ومشتركة لتحميل بيانات المنشأة بنسبة مئوية حقيقية
// تُستخدم بعد نجاح المصادقة لكلٍّ من:
//   1) تسجيل دخول المالك (بعد مسح البيانات / تسجيل الخروج / جهاز جديد)
//   2) انضمام عضو جديد للمنشأة بعد موافقة المدير
library;

import 'package:flutter/material.dart';

import '../core/theme.dart';
import '../data/sync/hydration_progress.dart';
import '../core/l10n.dart';

/// نافذة إفصاح مرتبة تعرض حالة المصادقة ثم شريط تحميل مع نسبة مئوية حقيقية.
class WorkspaceHydrationDialog extends StatelessWidget {
  final HydrationProgressController controller;
  final String workspaceLabel;
  final VoidCallback? onRetry;
  final VoidCallback? onClose;

  const WorkspaceHydrationDialog({
    super.key,
    required this.controller,
    this.workspaceLabel = '',
    this.onRetry,
    this.onClose,
  });

  /// يعرض النافذة دون السماح بالإغلاق العرضي أثناء الكتابة الذرية في SQLite.
  static Future<T?> show<T>(
    BuildContext context, {
    required HydrationProgressController controller,
    String workspaceLabel = '',
    VoidCallback? onRetry,
    VoidCallback? onClose,
  }) {
    return showDialog<T>(
      context: context,
      barrierDismissible: false,
      builder: (_) => WorkspaceHydrationDialog(
        controller: controller,
        workspaceLabel: workspaceLabel,
        onRetry: onRetry,
        onClose: onClose,
      ),
    );
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '';
    if (bytes < 1024) return '$bytes B';
    final kb = bytes / 1024;
    if (kb < 1024) return '${kb.toStringAsFixed(0)} KB';
    return '${(kb / 1024).toStringAsFixed(2)} MB';
  }

  static int _stageRank(HydrationPhase p) => switch (p) {
        HydrationPhase.idle => 0,
        HydrationPhase.authenticated => 1,
        HydrationPhase.checkingCloud => 2,
        HydrationPhase.downloadingSnapshot => 3,
        HydrationPhase.verifyingIntegrity => 4,
        HydrationPhase.applyingLocalDb => 5,
        HydrationPhase.syncingDelta => 6,
        HydrationPhase.verified => 7,
        HydrationPhase.failed => -1,
      };

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<HydrationProgressState>(
      valueListenable: controller,
      builder: (context, state, _) {
        final canPop =
            state.phase == HydrationPhase.failed ||
            state.phase == HydrationPhase.verified;
        final isFailed = state.phase == HydrationPhase.failed;
        final isDone = state.phase == HydrationPhase.verified;
        final primary = AppColors.primaryOf(context);
        final green = AppColors.greenOf(context);
        final danger = AppColors.dangerOf(context);
        final text1 = AppColors.textOf(context);
        final text2 = AppColors.text2Of(context);
        final text3 = AppColors.text3Of(context);
        final accent = isFailed
            ? danger
            : isDone
                ? green
                : primary;
        final accentSoft = isFailed
            ? AppColors.dangerSoftOf(context)
            : isDone
                ? AppColors.greenSoftOf(context)
                : AppColors.primarySoftOf(context);
        final rank = _stageRank(state.phase);
        final bytesLabel = state.bytesReceived > 0
            ? (state.bytesTotal > 0
                ? '${_formatBytes(state.bytesReceived)} / ${_formatBytes(state.bytesTotal)}'
                : _formatBytes(state.bytesReceived))
            : '';

        return PopScope(
          canPop: canPop,
          child: Directionality(
            textDirection: context.l10n.textDirection,
            child: Dialog(
              backgroundColor: AppColors.surfaceOf(context),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(22),
                side: BorderSide(color: AppColors.borderOf(context)),
              ),
              insetPadding: const EdgeInsets.symmetric(horizontal: 22, vertical: 24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(22, 22, 22, 18),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // رأس الحالة: نجاح الدخول / الانضمام أو خطأ واضح
                      Row(
                        children: [
                          Container(
                            width: 44,
                            height: 44,
                            decoration: BoxDecoration(
                              color: accentSoft,
                              borderRadius: BorderRadius.circular(14),
                            ),
                            child: Icon(
                              isFailed
                                  ? Icons.error_outline_rounded
                                  : Icons.verified_user_rounded,
                              color: accent,
                              size: 24,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  context.l10n.text(state.headline),
                                  style: TextStyle(
                                    fontSize: 15.5,
                                    fontWeight: FontWeight.w800,
                                    color: text1,
                                  ),
                                ),
                                if (workspaceLabel.trim().isNotEmpty) ...[
                                  const SizedBox(height: 2),
                                  Text(
                                    workspaceLabel.trim(),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                      color: text2,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 5,
                            ),
                            decoration: BoxDecoration(
                              color: accentSoft,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Text(
                              '${state.percent}%',
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w900,
                                color: accent,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 18),

                      // شريط التقدم المئوي الحقيقي
                      ClipRRect(
                        borderRadius: BorderRadius.circular(999),
                        child: TweenAnimationBuilder<double>(
                          tween: Tween<double>(
                            begin: 0,
                            end: (state.percent / 100.0).clamp(0.0, 1.0),
                          ),
                          duration: const Duration(milliseconds: 260),
                          curve: Curves.easeOutCubic,
                          builder: (_, value, __) => LinearProgressIndicator(
                            value: value,
                            minHeight: 10,
                            backgroundColor: AppColors.surface2Of(context),
                            color: accent,
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),

                      // وصف المرحلة الحالية
                      Text(
                        context.l10n.text(state.detail),
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.45,
                          color: isFailed ? danger : text2,
                          fontWeight:
                              isFailed ? FontWeight.w600 : FontWeight.w500,
                        ),
                      ),

                      if (bytesLabel.isNotEmpty ||
                          state.countsSummary.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 7,
                          ),
                          decoration: BoxDecoration(
                            color: AppColors.surface2Of(context),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Expanded(
                                child: Text(
                                  state.countsSummary.isNotEmpty
                                      ? context.l10n.text(state.countsSummary)
                                      : context.tr('جاري تنزيل البيانات...', 'Downloading data...'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: text2,
                                  ),
                                ),
                              ),
                              if (bytesLabel.isNotEmpty) ...[
                                const SizedBox(width: 8),
                                Text(
                                  bytesLabel,
                                  textDirection: TextDirection.ltr,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w700,
                                    color: text3,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],

                      if (!isFailed) ...[
                        const SizedBox(height: 14),
                        _StepRow(
                          label: state.isMemberFlow
                              ? context.tr('تأكيد العضوية والانضمام', 'Confirm membership & join')
                              : context.tr('توثيق الحساب والملكية', 'Verify account & ownership'),
                          completed: rank >= 1,
                          active: rank == 1,
                        ),
                        _StepRow(
                          label: context.tr('فحص وتنزيل بيانات المنشأة', 'Check & download workspace data'),
                          completed: rank >= 4,
                          active: rank == 2 || rank == 3,
                        ),
                        _StepRow(
                          label: context.tr('التحقق من السلامة والحفظ المحلي', 'Verify integrity & save locally'),
                          completed: rank >= 6,
                          active: rank == 4 || rank == 5,
                        ),
                        _StepRow(
                          label: context.tr('مطابقة أحدث العمليات', 'Sync latest transactions'),
                          completed: rank >= 7,
                          active: rank == 6,
                        ),
                      ],

                      if (!isFailed && !isDone) ...[
                        const SizedBox(height: 10),
                        Text(
                          context.tr('يرجى إبقاء التطبيق مفتوحاً حتى يكتمل تحميل البيانات بالكامل.', 'Please keep the app open until data loading completes.'),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 11,
                            color: text3,
                          ),
                        ),
                      ],

                      if (isFailed) ...[
                        const SizedBox(height: 16),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          children: [
                            TextButton(
                              onPressed: onClose ??
                                  () => Navigator.of(context).pop(),
                              child: Text(context.tr('إغلاق', 'Close')),
                            ),
                            if (state.canRetry && onRetry != null) ...[
                              const SizedBox(width: 8),
                              FilledButton.icon(
                                onPressed: onRetry,
                                icon: const Icon(
                                  Icons.refresh_rounded,
                                  size: 18,
                                ),
                                label: Text(context.tr('إعادة المحاولة', 'Retry')),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _StepRow extends StatelessWidget {
  final String label;
  final bool completed;
  final bool active;

  const _StepRow({
    required this.label,
    required this.completed,
    required this.active,
  });

  @override
  Widget build(BuildContext context) {
    final green = AppColors.greenOf(context);
    final primary = AppColors.primaryOf(context);
    final text2 = AppColors.text2Of(context);
    final text3 = AppColors.text3Of(context);

    Widget leading;
    if (completed) {
      leading = Icon(Icons.check_circle_rounded, size: 17, color: green);
    } else if (active) {
      leading = SizedBox(
        width: 15,
        height: 15,
        child: CircularProgressIndicator(
          strokeWidth: 2,
          color: primary,
        ),
      );
    } else {
      leading = Icon(Icons.radio_button_unchecked_rounded,
          size: 17, color: text3);
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3.5),
      child: Row(
        children: [
          SizedBox(width: 20, child: Center(child: leading)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: active || completed
                    ? FontWeight.w700
                    : FontWeight.w500,
                color: completed || active ? text2 : text3,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
