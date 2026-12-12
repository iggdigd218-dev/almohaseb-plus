import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/security.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import '../data/repository.dart';
import '../data/sync/account_workspace.dart';
import 'onboarding_screen.dart';

/// بوابة القفل — تعترض التطبيق قبل عرضه إن كانت البصمة مفعّلة.
///
/// تعيد المحاولة تلقائيًا عند العودة من الخلفية إذا فُعّل «القفل التلقائي».
class LockGate extends ConsumerStatefulWidget {
  final Widget child;
  const LockGate({super.key, required this.child});

  @override
  ConsumerState<LockGate> createState() => _LockGateState();
}

class _LockGateState extends ConsumerState<LockGate>
    with WidgetsBindingObserver {
  bool _checking = true;
  bool _locked = false;
  bool _expelled = false;
  bool _autoLock = false;
  bool _prompting = false;
  bool _bioAvailable = true;
  bool _hasPasswordFallback = false;
  String? _statusNote;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _init();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<bool> _detectPasswordFallback(Repo repo) async {
    try {
      final st = await repo.settings();
      if ((st['password_hash'] ?? '').trim().isNotEmpty ||
          (st['account.passwordHash'] ?? '').trim().isNotEmpty) {
        return true;
      }
      final wsId = repo.requireWorkspaceId.trim();
      if (wsId.isNotEmpty) {
        final prefs = await SharedPreferences.getInstance();
        final wsHash =
            (prefs.getString('workspace_pw_hash.$wsId') ?? '').trim();
        if (wsHash.isNotEmpty) return true;
      }
      final me = await repo.currentUser();
      if (me != null && me.password.trim().isNotEmpty) return true;
    } catch (_) {}
    return false;
  }

  Future<bool> _verifyFallbackPassword(String entered) async {
    final clean = entered.trim();
    if (clean.isEmpty) return false;
    final repo = ref.read(repoProvider);
    try {
      final wsId = repo.requireWorkspaceId.trim();
      if (wsId.isNotEmpty) {
        final localOk =
            await AccountWorkspace.verifyLocalWorkspacePassword(wsId, clean);
        if (localOk == true) return true;
      }
      final st = await repo.settings();
      for (final key in const ['password_hash', 'account.passwordHash']) {
        final h = (st[key] ?? '').trim();
        if (h.isNotEmpty && Security.verify(clean, h)) {
          return true;
        }
      }
      final me = await repo.currentUser();
      if (me != null &&
          me.password.trim().isNotEmpty &&
          Security.verify(clean, me.password.trim())) {
        return true;
      }
    } catch (_) {}
    return false;
  }

  Future<void> _init() async {
    var enabled = false;
    var expelled = false;
    var bioAvail = true;
    var hasPw = false;
    try {
      // نستخدم نفس الـ Repo المُهيّأ في main.dart عبر Riverpod — لا ننشئ اتصالاً جديدًا.
      final repo = ref.read(repoProvider);
      if (await repo.amIPermanentlyExpelled()) {
        await repo.resetToStandaloneAfterExpulsion();
        expelled = true;
      } else if (await repo.isWorkspacePermanentlyExpelled()) {
        expelled = true;
      } else {
        final st = await repo.settings().timeout(const Duration(seconds: 4));
        enabled = st['biometric'] == '1';
        _autoLock = st['autoLock'] == '1';
        try {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setBool(Security.kPrefBiometricMirror, enabled);
          await prefs.setBool(Security.kPrefAutoLockMirror, _autoLock);
        } catch (_) {}
        if (enabled) {
          bioAvail = await Security.biometricsAvailable();
          hasPw = await _detectPasswordFallback(repo);
        }
      }
    } catch (_) {
      // قاعدة البيانات غير متاحة مؤقتاً: نعتمد على مرآة SharedPreferences بمبدأ الإغلاق الآمن (Fail-Closed).
      try {
        final prefs = await SharedPreferences.getInstance();
        enabled = prefs.getBool(Security.kPrefBiometricMirror) ?? false;
        _autoLock = prefs.getBool(Security.kPrefAutoLockMirror) ?? false;
      } catch (_) {
        enabled = false;
      }
      if (enabled) {
        bioAvail = await Security.biometricsAvailable();
      }
    }
    if (!mounted) return;
    if (expelled) {
      setState(() {
        _checking = false;
        _expelled = true;
        _locked = true;
      });
      return;
    }
    if (!enabled) {
      setState(() {
        _checking = false;
        _locked = false;
      });
      return;
    }
    setState(() {
      _checking = false;
      _locked = true;
      _bioAvailable = bioAvail;
      _hasPasswordFallback = hasPw;
    });
    await _unlock();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && _autoLock && !_locked) {
      setState(() => _locked = true);
    }
  }

  Future<void> _unlockWithPassword() async {
    if (!mounted) return;
    final ctrl = TextEditingController();
    var errorText = '';
    final unlocked = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlgState) => AlertDialog(
          title: const Text('فتح القفل بكلمة المرور'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: ctrl,
                obscureText: true,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: 'كلمة مرور الحساب / المنشأة',
                  errorText: errorText.isEmpty ? null : errorText,
                  border: const OutlineInputBorder(),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () async {
                final ok = await _verifyFallbackPassword(ctrl.text);
                if (!ctx.mounted) return;
                if (ok) {
                  Navigator.pop(ctx, true);
                } else {
                  setDlgState(() => errorText = 'كلمة المرور غير صحيحة');
                }
              },
              child: const Text('تحقق'),
            ),
          ],
        ),
      ),
    );
    ctrl.dispose();
    if (unlocked == true && mounted) {
      setState(() {
        _locked = false;
        _statusNote = null;
      });
    }
  }

  Future<void> _unlock() async {
    if (_prompting) return;
    _prompting = true;
    try {
      final bioAvail = await Security.biometricsAvailable();
      if (mounted && bioAvail != _bioAvailable) {
        setState(() => _bioAvailable = bioAvail);
      }
      if (bioAvail) {
        final ok = await Security.authenticate();
        if (ok && mounted) {
          setState(() {
            _locked = false;
            _statusNote = null;
          });
        }
        return;
      }
      final hasPw = await _detectPasswordFallback(ref.read(repoProvider));
      if (mounted && hasPw != _hasPasswordFallback) {
        setState(() => _hasPasswordFallback = hasPw);
      }
      if (hasPw) {
        await _unlockWithPassword();
      } else if (mounted) {
        setState(() {
          _statusNote =
              'البصمة غير متاحة حالياً — استخدم كلمة المرور أو أعد تسجيل الدخول';
        });
      }
    } finally {
      _prompting = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_checking) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (_expelled) {
      return Scaffold(
        backgroundColor: AppColors.bgOf(context),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.block, size: 56, color: Colors.redAccent),
                const SizedBox(height: 16),
                const Text(
                  'تم إلغاء الوصول / ارتباطك ملغى من قِبل المنشأة',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 20),
                FilledButton.icon(
                  onPressed: () {
                    Navigator.of(context).pushAndRemoveUntil(
                      MaterialPageRoute(
                        builder: (_) => const OnboardingScreen(
                          initialNotice:
                              'تم إلغاء الوصول / ارتباطك ملغى من قِبل المنشأة',
                        ),
                      ),
                      (_) => false,
                    );
                  },
                  icon: const Icon(Icons.exit_to_app),
                  label: const Text('العودة لشاشة البداية'),
                ),
              ],
            ),
          ),
        ),
      );
    }
    if (!_locked) return widget.child;

    return Scaffold(
      backgroundColor: AppColors.bgOf(context),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(28),
                child: Image.asset(
                  'assets/images/logo.png',
                  width: 112,
                  height: 112,
                  // (PR-8) حدة Retina للشعار + كاش بكثافة البكسل.
                  cacheWidth: crispCacheWidth(context, 112),
                  filterQuality: FilterQuality.medium,
                ),
              ),
              const SizedBox(height: 18),
              Icon(
                _bioAvailable ? Icons.fingerprint : Icons.lock_outline,
                size: 46,
                color: AppColors.primaryOf(context),
              ),
              const SizedBox(height: 12),
              Text(
                'المحاسب',
                style: TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w800,
                  color: AppColors.primaryOf(context),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                _statusNote ??
                    (_bioAvailable
                        ? 'التطبيق مقفل — أكّد هويتك بالبصمة للمتابعة'
                        : 'التطبيق مقفل — أكّد هويتك للمتابعة'),
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13.5,
                  color: AppColors.text2Of(context),
                ),
              ),
              const SizedBox(height: 28),
              if (_bioAvailable)
                FilledButton.icon(
                  onPressed: _unlock,
                  icon: const Icon(Icons.lock_open_outlined),
                  label: const Text('فتح القفل'),
                ),
              if (_hasPasswordFallback) ...[
                if (_bioAvailable) const SizedBox(height: 10),
                FilledButton.tonalIcon(
                  onPressed: _unlockWithPassword,
                  icon: const Icon(Icons.password_outlined),
                  label: const Text('فتح بكلمة المرور'),
                ),
              ],
              if (!_bioAvailable && !_hasPasswordFallback) ...[
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  onPressed: () {
                    Navigator.of(context).pushAndRemoveUntil(
                      MaterialPageRoute(
                        builder: (_) => const OnboardingScreen(),
                      ),
                      (_) => false,
                    );
                  },
                  icon: const Icon(Icons.login_outlined),
                  label: const Text('إعادة تسجيل الدخول'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
