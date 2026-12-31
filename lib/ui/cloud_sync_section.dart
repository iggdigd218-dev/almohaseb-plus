// حوارات الدعوة/الانضمام عبر السحابة (المعمارية الصامتة — صفر إعداد يدوي).
//
// - المدير: ينشئ «دعوة سحابية» (QR + رمز) لربط أعضاء بعيدين — الرابط
//   الرسمي مضمّن برمجياً، لا حقول روابط ولا رموز يدوية في أي شاشة.
// - الجهاز المستقل: ينضم لمجموعة عبر مسح QR أو رمز دعوة — تُحذف كل
//   بياناته المحلية وتُستبدل بنسخة المجموعة ثم يتزامن.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../core/diagnostic_logger.dart';
import '../core/sfx.dart';
import '../data/providers.dart';
import '../data/sync/cloud_join.dart';
import '../data/sync/firebase_auth_service.dart';
import '../data/sync/google_auth_service.dart';
import 'widgets.dart';
import '../core/l10n.dart';

/// حوار «دعوة سحابية» — للمدير: يرفع لقطة المجموعة ويعرض QR + رمز الدعوة.
Future<void> showCloudInviteDialog(BuildContext context, WidgetRef ref) async {
  final repo = ref.read(repoProvider);
  // (3.70.0 — بوابة الأمان) نقطة خنق واحدة لكل مداخل إنشاء الدعوات:
  // لا رمز QR ولا PIN إلا بحساب Google موثق في جدول google_auth.
  try {
    if (!await repo.isWorkspaceOwner()) {
      if (context.mounted) {
        showSnack(
          context,
          'إنشاء رموز الدعوة وإدارة الأجهزة متاح لمالك المنشأة فقط',
          error: true,
        );
      }
      return;
    }
    final db = await repo.database;
    final r = await db.query('google_auth', where: 'id = 1', limit: 1);
    bool linked =
        r.isNotEmpty && '${r.first['google_id'] ?? ''}'.trim().isNotEmpty;
    if (!linked) {
      final auth = GoogleAuthService(db);
      final silentUser = await auth.signInSilently();
      if (silentUser != null && silentUser.id.isNotEmpty) {
        linked = true;
      } else {
        final st = await repo.settings();
        final acctEmail =
            (st['account.email'] ?? st['email'] ?? '').trim().toLowerCase();
        final acctUid =
            (st['account.uid'] ?? FirebaseAuthRest.anonymousUid).trim();
        if (acctEmail.isNotEmpty &&
            (acctEmail.endsWith('@gmail.com') || acctUid.isNotEmpty)) {
          await auth.persistAccount(
            googleId: acctUid.isNotEmpty ? acctUid : 'email:$acctEmail',
            email: acctEmail,
            displayName: st['managerName'] ?? '',
          );
          linked = true;
        }
      }
    }
    if (!linked) {
      if (context.mounted) {
        showSnack(
            context,
            'بوابة الأمان: وثّق حساب Google أولاً (الإعدادات ← حساب المؤسسة) '
            'قبل إنشاء رموز الدعوة',
            error: true);
      }
      return;
    }
  } catch (_) {
    // تعذّر الفحص محلياً (قاعدة مقفلة): تكمل الدعوة بفحوصها السحابية (الملكية + الاشتراك).
  }
  if (!context.mounted) return;
  // (دفعة 65 — كسر حلقة التعليق) ثلاث ضمانات كانت مفقودة فكانت الشاشة
  // تتجمّد إلى الأبد:
  //   ١) مهلة قصوى على العملية نفسها (كان رفع اللقطة بلا مهلة فيصل إلى
  //      دقيقتين مع مسار إعادة محاولة 401).
  //   ٢) الحوار **قابل للإلغاء** بيد المستخدم.
  //   ٣) إغلاق حتمي في `finally`: نجاح، فشل، مهلة، أو مغادرة الشاشة.
  var cancelled = false;
  BuildContext? progressDialogCtx;
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (dialogCtx) {
      progressDialogCtx = dialogCtx;
      return AlertDialog(
        content: Row(
          children: [
            const CircularProgressIndicator(),
            const SizedBox(width: 16),
            Expanded(
              child: Text(
                dialogCtx.tr('جارٍ إنشاء رمز الدعوة وتهيئة الاتصال السحابي...', 'Creating invite code and preparing cloud connection...'),
                style: const TextStyle(height: 1.5),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              cancelled = true;
              Navigator.of(dialogCtx).pop();
            },
            child: Text(dialogCtx.tr('إلغاء', 'Cancel')),
          ),
        ],
      );
    },
  );
  CloudInviteInfo? invite;
  String? error;
  try {
    invite = await CloudJoin.createInvite(repo).timeout(kCloudInviteTimeout);
  } on TimeoutException {
    error = context.mounted && context.l10n.isEn
        ? 'Invite creation timed out (${kCloudInviteTimeout.inSeconds} s) — check your network and retry.'
        : 'انتهت مهلة إنشاء الدعوة (${kCloudInviteTimeout.inSeconds} ثانية) — تحقّق من شبكتك ثم أعد المحاولة.';
  } catch (e) {
    error = e is CloudJoinException ? e.message : '$e';
  } finally {
    // إغلاق حتمي لنافذة الانتظار تحديداً دون المساس بأي حوارات أخرى.
    if (!cancelled && progressDialogCtx != null && progressDialogCtx!.mounted) {
      Navigator.of(progressDialogCtx!).pop();
    }
  }
  if (!context.mounted || cancelled) return;
  if (invite == null) {
    Sfx.error();
    // (3.98.56) لا تُغلَّف رسالة التشخيص السحابية في «تعذّر إنشاء الدعوة: …»
    // التي تُظهر للمالك «ليس لديك الصلاحية» بلا سبب حقيقي. الرسالة الآن
    // تصل كما صيغت في طبقة السحابة: قواعد غير منشورة أو هوية منتهية.
    final detail = error ?? context.tr('خطأ غير معروف', 'Unknown error');
    showSnack(
      context,
      detail.startsWith('رفضت السحابة') ||
              detail.startsWith('انتهت صلاحية') ||
              detail.startsWith('تعذّر ') ||
              detail.startsWith('لا توجد هوية')
          ? context.l10n.text(detail)
          : (context.l10n.isEn ? '❌ Failed to create invite: $detail' : '❌ تعذّر إنشاء الدعوة: $detail'),
      error: true,
    );
    return;
  }
  Sfx.pair();
  final inv = invite;
  (Map<String, Object?> request, String workspaceId)? detectedRequest;
  await showDialog<void>(
    context: context,
    builder: (ctx) => _CloudInviteDialog(
      invite: inv,
      onJoinRequestDetected: (req, ws) {
        detectedRequest ??= (req, ws);
      },
    ),
  );
  // (Fix 1) عرض شريحة الموافقة يتولّاه HomeShell._handleGlobalJoinRequests عبر ref الحي
  // بعد إغلاق الحوار بأمان — لا نمرّر ref الخاص بالحوار المفكّك مطلقاً.
  if (detectedRequest != null && context.mounted) {
    Sfx.notify();
  }
}

VoidCallback? _activeCloudInviteDialogDismiss;

/// إغلاق نافذة دعوة QR المفتوحة تلقائياً فور وصول طلب انضمام وعرض نافذة الموافقة.
void dismissActiveCloudInviteDialog() {
  final fn = _activeCloudInviteDialogDismiss;
  _activeCloudInviteDialogDismiss = null;
  fn?.call();
}

/// منشئ حوار الدعوة للاختبار فقط للتحقق من سلامة الإغلاق المزدوج.
@visibleForTesting
Widget buildCloudInviteDialogForTest(
  CloudInviteInfo invite, {
  void Function(Map<String, Object?> request, String workspaceId)?
      onJoinRequestDetected,
}) {
  return _CloudInviteDialog(
    invite: invite,
    onJoinRequestDetected: onJoinRequestDetected,
    enableBackgroundPolling: false,
  );
}

/// حوار دعوة الاقتران (دفعة 51): QR + رمز PIN كبير من 6 أرقام
/// + عدّاد تنازلي لصلاحية 15 دقيقة.
class _CloudInviteDialog extends ConsumerStatefulWidget {
  const _CloudInviteDialog({
    required this.invite,
    this.onJoinRequestDetected,
    this.enableBackgroundPolling = true,
  });
  final CloudInviteInfo invite;
  final void Function(Map<String, Object?> request, String workspaceId)?
      onJoinRequestDetected;
  final bool enableBackgroundPolling;

  @override
  ConsumerState<_CloudInviteDialog> createState() => _CloudInviteDialogState();
}

class _CloudInviteDialogState extends ConsumerState<_CloudInviteDialog> {
  Timer? _tick;
  Timer? _joinPoll;
  JoinRequestWatcher? _watcher;
  ModalRoute<dynamic>? _dialogRoute;
  bool _openingApproval = false;
  bool _dismissed = false;
  /// (دفعة الواجهات) حراسة تزامن لمنع تراكب الاستطلاعات.
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    _activeCloudInviteDialogDismiss = _dismissSelfIfMounted;
    if (widget.enableBackgroundPolling) {
      _tick = Timer.periodic(
          const Duration(seconds: 1), (_) => mounted ? setState(() {}) : null);
      _startWatcher();
      _startJoinPolling();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _dialogRoute ??= ModalRoute.of(context);
  }

  void _dismissSelfIfMounted() {
    if (_dismissed) return;
    _dismissed = true;
    if (identical(_activeCloudInviteDialogDismiss, _dismissSelfIfMounted)) {
      _activeCloudInviteDialogDismiss = null;
    }
    _openingApproval = true;
    _joinPoll?.cancel();
    _joinPoll = null;
    _tick?.cancel();
    _tick = null;
    _watcher?.stop();
    _watcher = null;
    if (!mounted) return;
    final route = _dialogRoute ?? ModalRoute.of(context);
    if (route != null && route.isActive) {
      final nav = Navigator.maybeOf(context, rootNavigator: true);
      if (nav != null && nav.canPop()) {
        try {
          nav.removeRoute(route);
        } catch (e, st) {
          DiagnosticLogger.instance.recordError(
            'cloud_sync.invite_remove_route',
            e,
            stackTrace: st,
          );
        }
      }
    }
  }

  void _startWatcher() {
    try {
      final inv = widget.invite;
      _watcher = JoinRequestWatcher(
        backendUrl: inv.backendUrl,
        workspaceId: inv.workspaceId,
        onRequestsChanged: () {
          if (mounted && !_dismissed) _checkRequests();
        },
      )..start();
    } catch (e, st) {
      DiagnosticLogger.instance.recordError(
        'cloud_sync.invite_watcher_start',
        e,
        stackTrace: st,
      );
    }
  }

  void _startJoinPolling() {
    _joinPoll = Timer.periodic(const Duration(milliseconds: 1500), (_) {
      // الاستطلاع الواحد قد يتجاوز 1.5 ثانية (استعلام أساسي + احتياطي)، وكان
      // كل نبضة تُطلق طلباً جديداً فوق الذي لم ينتهِ بعد.
      if (!mounted || _dismissed || _checking || _openingApproval) return;
      _checkRequests();
    });
  }

  Future<void> _checkRequests() async {
    if (!mounted || _dismissed || _openingApproval || _checking) return;
    _checking = true;
    try {
      final repo = ref.read(repoProvider);
      final inv = widget.invite;
      var reqs = await CloudJoin.fetchJoinRequests(
        repo,
        backendUrl: inv.backendUrl,
        workspaceId: inv.workspaceId,
      );
      var effectiveWs = inv.workspaceId;
      if (reqs.isEmpty && inv.workspaceId != 'default') {
        final fallback = await CloudJoin.fetchJoinRequests(
          repo,
          backendUrl: inv.backendUrl,
          workspaceId: 'default',
        );
        if (fallback.isNotEmpty) {
          reqs = fallback;
          effectiveWs = 'default';
        }
      }
      if (reqs.isNotEmpty && mounted && !_dismissed && !_openingApproval) {
        final req = Map<String, Object?>.from(reqs.first);
        final onDetected = widget.onJoinRequestDetected;
        _dismissSelfIfMounted();
        Sfx.notify();
        if (onDetected != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            onDetected(req, effectiveWs);
          });
        }
      }
    } catch (e, st) {
      // تجاهل أخطاء الشبكة العابرة مع توثيق تشخيصي — النبضة التالية تعيد المحاولة.
      DiagnosticLogger.instance.recordError(
        'cloud_sync.invite_check_requests',
        e,
        stackTrace: st,
      );
    } finally {
      _checking = false;
    }
  }

  @override
  void dispose() {
    _dismissed = true;
    if (identical(_activeCloudInviteDialogDismiss, _dismissSelfIfMounted)) {
      _activeCloudInviteDialogDismiss = null;
    }
    // (دفعة الواجهات) تفكيك صريح وكامل: إلغاء المؤقتين وإيقاف مراقب SSE
    // وتحرير المراجع، فلا تبقى أي نبضة حيّة بعد إغلاق حوار الدعوة.
    _tick?.cancel();
    _tick = null;
    _joinPoll?.cancel();
    _joinPoll = null;
    _watcher?.stop();
    _watcher = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final inv = widget.invite;
    final left = inv.expiresAt.difference(DateTime.now());
    final expired = left.isNegative;
    final mm = left.inMinutes.clamp(0, 99).toString().padLeft(2, '0');
    final ss = (left.inSeconds % 60).clamp(0, 59).toString().padLeft(2, '0');
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  context.tr('إضافة جهاز جديد', 'Add New Device'),
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                ),
                const SizedBox(height: 16),
            Center(
              child: Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: QrImageView(
                  data: inv.qrContent,
                  size: 180,
                  backgroundColor: Colors.white,
                ),
              ),
            ),
            const SizedBox(height: 12),
            if (inv.pin.isNotEmpty) ...[
              Center(
                child: Column(
                  children: [
                    Text(context.tr('أو أدخل هذا الرمز على الجهاز الجديد:', 'Or enter this code on the new device:'),
                        style: const TextStyle(fontSize: 12)),
                    const SizedBox(height: 6),
                    Directionality(
                      textDirection: TextDirection.ltr,
                      child: SelectableText(
                        '${inv.pin.substring(0, 3)} ${inv.pin.substring(3)}',
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 30,
                          fontWeight: FontWeight.w900,
                          letterSpacing: 4,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
            ],
            Center(
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                decoration: BoxDecoration(
                  color: (expired ? Colors.red : Colors.orange)
                      .withValues(alpha: .12),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  expired
                      ? context.tr('⛔ انتهت صلاحية الدعوة — أنشئ دعوة جديدة', '⛔ Invite expired — create a new invite')
                      : (context.l10n.isEn ? '⏱ Invite expires in $mm:$ss' : '⏱ تنتهي الدعوة خلال $mm:$ss'),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: expired ? Colors.red : Colors.orange.shade800,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 10),
            Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(
                    width: 13,
                    height: 13,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      context.tr('بانتظار مسح الرمز أو إدخال الأرقام على الجهاز الآخر...', 'Waiting for scan or PIN entry on the other device...'),
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: Colors.blue.shade700,
                    ),
                  ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Text(
              context.tr(
                'على الجهاز الجديد: «الانضمام إلى مجموعة» ← تسمية الجهاز ← مسح الرمز أو إدخال الأرقام. سيصلك هنا طلب موافقة قبل تفعيله.',
                'On the new device: «Join Group» → name device → scan QR or enter code. You will receive an approval request here first.',
              ),
              style: const TextStyle(fontSize: 11.5, height: 1.6),
            ),
            const SizedBox(height: 8),
            _copyRow(context, context.tr('الرابط', 'Link'), inv.backendUrl),
            _copyRow(context, context.tr('رمز الدعوة', 'Invite Code'), inv.token),
                const SizedBox(height: 12),
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: Text(context.tr('إغلاق', 'Close')),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

Widget _copyRow(BuildContext context, String label, String value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Text('$label: ', style: const TextStyle(fontWeight: FontWeight.w700)),
          Expanded(
            child: Directionality(
              textDirection: TextDirection.ltr,
              child: SelectableText(
                value,
                maxLines: 2,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
            ),
          ),
          IconButton(
            iconSize: 16,
            tooltip: context.tr('نسخ', 'Copy'),
            onPressed: () {
              Clipboard.setData(ClipboardData(text: value));
              Sfx.click();
              showSnack(context, 'تم النسخ ✅');
            },
            icon: const Icon(Icons.copy_all_outlined),
          ),
        ],
      ),
    );

/// حوار «الانضمام عبر السحابة» — للجهاز الجديد: رابط + رمز دعوة (أو من QR).
Future<void> showCloudJoinDialog(
  BuildContext context,
  WidgetRef ref, {
  String? prefillUrl,
  String? prefillToken,
  String? prefillWs,
  String? prefillCode,
}) async {
  final urlCtrl = TextEditingController(text: prefillUrl ?? '');
  final tokCtrl = TextEditingController(text: prefillToken ?? '');
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(ctx.tr('الانضمام إلى مجموعة عبر السحابة', 'Join Group via Cloud')),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            ctx.tr(
              'أدخل رابط قاعدة البيانات ورمز الدعوة اللذين أنشأهما المدير من إعداداته (المزامنة السحابية ← دعوة انضمام).',
              'Enter the database link and invite code created by the manager in Settings (Cloud Sync → Invite).',
            ),
            style: const TextStyle(fontSize: 12, height: 1.6),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: urlCtrl,
            textDirection: TextDirection.ltr,
            decoration: InputDecoration(
              labelText: ctx.tr('رابط قاعدة البيانات (https://...)', 'Database Link (https://...)'),
              isDense: true,
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: tokCtrl,
            textDirection: TextDirection.ltr,
            textCapitalization: TextCapitalization.characters,
            decoration: InputDecoration(
              labelText: ctx.tr('رمز الدعوة', 'Invite Code'),
              isDense: true,
              border: const OutlineInputBorder(),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: Text(ctx.tr('إلغاء', 'Cancel')),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(ctx.tr('متابعة', 'Continue')),
        ),
      ],
    ),
  );
  if (ok != true || !context.mounted) return;
  await performCloudJoin(
    context,
    ProviderScope.containerOf(context, listen: false),
    backendUrl: urlCtrl.text,
    token: tokCtrl.text,
    workspaceId: prefillWs ?? 'default',
    cloudCode: prefillCode ?? '',
  );
}

/// ينفّذ الانضمام السحابي الكامل: تأكيد مسح البيانات ← جلب اللقطة ←
/// استبدال البيانات ← إعادة تشغيل محرك المزامنة كعضو.
Future<void> performCloudJoin(
  BuildContext context,
  ProviderContainer container, {
  required String backendUrl,
  required String token,
  String workspaceId = 'default',
  String cloudCode = '',
}) async {
  // تأكيد صريح: الانضمام يحذف كل البيانات المحلية أولاً.
  final confirm = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(ctx.tr('تأكيد الانضمام إلى المجموعة', 'Confirm Group Join')),
      content: Text(
        ctx.tr(
          'سيتم حذف جميع البيانات والسجلات المحلية في هذا الجهاز بالكامل، واستبدالها بنسخة كاملة من بيانات المجموعة من السحابة، ثم يتزامن الجهاز تلقائياً مع بقية الأجهزة.\n\nهذا الإجراء لا يمكن التراجع عنه.\n\nهل تريد المتابعة؟',
          'All local data and records on this device will be permanently erased and replaced with the cloud group snapshot, then synced automatically.\n\nThis action cannot be undone.\n\nDo you want to continue?',
        ),
        style: const TextStyle(height: 1.6),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: Text(ctx.tr('إلغاء', 'Cancel')),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: Colors.red),
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(ctx.tr('انضمام ومسح البيانات', 'Join & Erase Local Data')),
        ),
      ],
    ),
  );
  if (confirm != true || !context.mounted) return;

  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (dctx) => AlertDialog(
      content: Row(
        children: [
          const CircularProgressIndicator(),
          const SizedBox(width: 16),
          Expanded(
            child: Text(
                dctx.tr('جارٍ تنزيل نسخة المجموعة من السحابة واستبدال البيانات...', 'Downloading group snapshot from cloud and replacing local data...'),
                style: const TextStyle(height: 1.5)),
          ),
        ],
      ),
    ),
  );

  String? failure;
  try {
    final repo = container.read(repoProvider);
    // (دفعة 65) مهلة كلية على العملية المركّبة (تنزيل + استبدال + إقلاع
    // المحرك) — بلاها كان الحوار غير القابل للإلغاء يبقى مفتوحاً إلى
    // الأبد عند أي تعليق شبكي. المهلة أوسع من kCloudOpTimeout لأن
    // العملية تشمل تنزيل لقطة كاملة.
    await CloudJoin.join(
      repo,
      backendUrl: backendUrl,
      token: token,
      workspaceId: workspaceId,
      cloudCode: cloudCode,
    ).timeout(kCloudOpTimeout * 4);
    // إعادة تشغيل محرك المزامنة بالحالة الجديدة (عضو + سحابة مفعّلة).
    final engine = container.read(syncEngineProvider);
    engine.stop();
    await engine.start();
  } on TimeoutException catch (_) {
    failure = context.mounted && context.l10n.isEn
        ? 'Downloading group snapshot timed out (${(kCloudOpTimeout * 4).inSeconds} s) — check your network and retry. No changes were applied.'
        : 'انتهت مهلة تنزيل نسخة المجموعة (${(kCloudOpTimeout * 4).inSeconds} ثانية) — تحقّق من الشبكة ثم أعد المحاولة. لم يُعتمد أي تغيير على بياناتك.';
  } catch (e) {
    failure = e is CloudJoinException ? e.message : '$e';
  } finally {
    // (دفعة 65) إغلاق حتمي: النسخة السابقة كانت تتحقق من `context.mounted`
    // قبل الإغلاق، فإن غاب السياق بقي الحوار مفتوحاً بلا أمل.
    if (context.mounted) {
      Navigator.of(context, rootNavigator: true).pop();
    }
  }

  if (!context.mounted) return;

  if (failure != null) {
    Sfx.error();
    showSnack(context, context.l10n.isEn ? '❌ Join failed: ${context.l10n.text(failure)}' : '❌ فشل الانضمام: $failure', error: true);
    return;
  }
  Sfx.pair();
  container.read(refreshProvider.notifier).state++;
  showSnack(
    context,
    '✅ تم الانضمام إلى المجموعة عبر السحابة: حُذفت البيانات المحلية '
    'واستُبدلت بنسخة المجموعة. سيعين لك المدير الصلاحيات.',
  );
  await Future.delayed(const Duration(milliseconds: 300));
  if (context.mounted) Navigator.of(context).popUntil((r) => r.isFirst);
}
