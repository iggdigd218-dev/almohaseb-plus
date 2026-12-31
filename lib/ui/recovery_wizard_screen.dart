// معالج الاستعادة الذكي متعدد الصفحات — (يستبدل مسار الحزمة اليدوية R-01/R-06)
//
// الصفحات:
//   1) تحديد الحساب (بريد أو رقم هاتف) والتحقق من وجود المنشأة في الفهارس.
//   2) سؤال «آخر كلمة مرور تتذكرها» → يُقارن ببصمات المنشأة الحالية/السابقة.
//   3) أسئلة الملكية: اسم المنشأة + النشاط/التواصل.
//   4) تسجيل كلمة مرور جديدة (بعد اجتياز التقييم) ثم الدخول بها.
//
// التقييم يجري في الخلفية بين الصفحات عبر `RecoveryScorer` (محلي داخل
// التطبيق، لا يُرسل أي إجابة إلى أي خدمة خارجية).
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/app_error_mapper.dart';
import '../core/cloud_config.dart';
import '../core/security.dart';
import '../core/sfx.dart';
import '../data/providers.dart';
import '../data/sync/account_workspace.dart';
import '../data/sync/firebase_auth_service.dart';
import '../data/sync/recovery_wizard_logic.dart';
import 'onboarding_screen.dart' show ForgotPasswordRecoveryScreen;
import '../core/l10n.dart';

class RecoveryWizardScreen extends ConsumerStatefulWidget {
  const RecoveryWizardScreen({
    super.key,
    this.initialIdentifier = '',
    this.countryDialCode = '+967',
  });

  final String initialIdentifier;
  final String countryDialCode;

  @override
  ConsumerState<RecoveryWizardScreen> createState() =>
      _RecoveryWizardScreenState();
}

class _RecoveryWizardScreenState extends ConsumerState<RecoveryWizardScreen> {
  static const int kSteps = 4;

  final _identifierCtrl = TextEditingController();
  final _lastPasswordCtrl = TextEditingController();
  final _storeNameCtrl = TextEditingController();
  final _activityCtrl = TextEditingController();
  final _contactCtrl = TextEditingController();
  final _newPasswordCtrl = TextEditingController();
  final _confirmPasswordCtrl = TextEditingController();
  final _supportCodeCtrl = TextEditingController();
  bool _useSupportCode = true;

  int _step = 0;
  bool _busy = false;
  String? _error;
  String? _infoMsg;
  String _backendUrl = '';

  RecoveryTargetSnapshot _target = RecoveryTargetSnapshot.missing;
  double _passwordMatch = 0;
  RecoveryAssessment _assessment = RecoveryAssessment.empty;
  bool _passwordSaved = false;

  @override
  void initState() {
    super.initState();
    _identifierCtrl.text = widget.initialIdentifier;
  }

  @override
  void dispose() {
    for (final c in [
      _identifierCtrl,
      _lastPasswordCtrl,
      _storeNameCtrl,
      _activityCtrl,
      _contactCtrl,
      _newPasswordCtrl,
      _confirmPasswordCtrl,
      _supportCodeCtrl,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<String> _resolveBackend() async {
    if (_backendUrl.isNotEmpty) return _backendUrl;
    try {
      final repo = ref.read(repoProvider);
      final st = await repo.settings();
      _backendUrl = effectiveBackendUrl(st['cloudBackendUrl']);
    } catch (_) {}
    return _backendUrl;
  }


  bool _identifierValid(String v) {
    final s = v.trim();
    if (s.contains('@')) return s.contains('.');
    return s.replaceAll(RegExp(r'[^0-9]'), '').length >= 7;
  }

  Future<void> _openSupportOrEmailRecovery() async {
    if (_busy) return;
    Sfx.click();
    final raw = _identifierCtrl.text.trim();
    final email = _target.ownerEmail.contains('@') &&
            !AccountWorkspace.isInternalPhoneEmail(_target.ownerEmail)
        ? _target.ownerEmail
        : (raw.contains('@') ? raw : '');
    final phone = _target.phone.trim().isNotEmpty
        ? _target.phone.trim()
        : (!raw.contains('@') ? raw : '');
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ForgotPasswordRecoveryScreen(
          initialEmail: email,
          initialPhone: phone,
        ),
      ),
    );
  }

  // ── استرجاع بكود الإدارة ──
  Future<void> _submitSupportCode() async {
    final id = _identifierCtrl.text.trim();
    final code = _supportCodeCtrl.text.trim();
    final pass = _newPasswordCtrl.text.trim();
    final confirm = _confirmPasswordCtrl.text.trim();

    if (code.length < 6) {
      setState(() => _error = 'يرجى إدخال كود الاسترجاع المكون من 6 أرقام.');
      return;
    }
    if (pass.length < 6) {
      setState(() => _error = 'كلمة المرور الجديدة يجب ألا تقل عن 6 أحرف.');
      return;
    }
    if (pass != confirm) {
      setState(() => _error = 'كلمتا المرور غير متطابقتين.');
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
      _infoMsg = null;
    });

    try {
      final url = await _resolveBackend();
      final repo = ref.read(repoProvider);
      final res = await AccountWorkspace.verifyAndConsumeResetCode(
        backendUrl: url,
        identifier: id,
        code: code,
        newPassword: pass,
        repo: repo,
      );
      if (!mounted) return;
      if (!res.success) {
        setState(() {
          _busy = false;
          _error = res.error ?? 'تعذّر التحقق من كود الاسترجاع.';
        });
        Sfx.error();
        return;
      }

      try {
        final newHash = Security.hash(pass);
        await repo.setSetting('password_hash', newHash);
        await repo.setSetting('account.passwordHash', newHash);
        if (res.workspaceId.isNotEmpty) {
          await AccountWorkspace.updateLocalWorkspacePasswordCache(
            workspaceId: res.workspaceId,
            newHash: newHash,
            repo: repo,
          );
          await repo.setSetting('cloudWorkspaceId', res.workspaceId);
        }
        if (res.ownerEmail.isNotEmpty) {
          await repo.setSetting('account.email', res.ownerEmail);
          await repo.setSetting('email', res.ownerEmail);
        }
      } catch (_) {}

      Sfx.success();
      setState(() {
        _busy = false;
        _infoMsg = 'تم اعتماد كلمة المرور بنجاح ✓ جارٍ تحويلك لتسجيل الدخول...';
      });

      await Future<void>.delayed(const Duration(milliseconds: 1400));
      if (mounted) {
        Navigator.of(context).pop(true);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = AppErrorMapper.toUserFriendlyMessage(e);
      });
      Sfx.error();
    }
  }

  // ── الصفحة 1: تحديد الحساب ──
  Future<void> _submitIdentifier() async {
    final raw = _identifierCtrl.text.trim();
    if (!_identifierValid(raw)) {
      setState(() => _error =
          'أدخل بريدًا إلكترونيًا صحيحًا أو رقم هاتف مسجل (7 أرقام على الأقل)');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final url = await _resolveBackend();
      if (url.isEmpty) {
        setState(() {
          _busy = false;
          _error = 'لا يوجد اتصال سحابي مُهيّأ — يلزم الاتصال للتحقق من الحساب.';
        });
        return;
      }
      final target = await AccountWorkspace.resolveRecoveryTarget(
        backendUrl: url,
        identifier: raw,
        countryDialCode: widget.countryDialCode,
      );
      if (!mounted) return;
      if (!target.exists) {
        setState(() {
          _busy = false;
          _error = 'لم نجد منشأة مرتبطة بهذا المعرّف. تحقق من البريد/الرقم '
              'أو تواصل مع الدعم.';
        });
        Sfx.error();
        return;
      }
      Sfx.success();
      setState(() {
        _busy = false;
        _target = target;
        _step = 1;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = AppErrorMapper.toUserFriendlyMessage(e);
      });
    }
  }

  // ── الصفحة 2: آخر كلمة مرور ──
  Future<void> _submitPasswordRecall() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final url = await _resolveBackend();
      _passwordMatch = await AccountWorkspace.passwordRecallScore(
        backendUrl: url,
        workspaceId: _target.workspaceId,
        candidate: _lastPasswordCtrl.text,
      );
      if (_passwordMatch >= 1.0 && _lastPasswordCtrl.text.trim().isNotEmpty) {
        final recalledPw = _lastPasswordCtrl.text.trim();
        final authCandidates = <String>{
          if (_target.ownerEmail.contains('@'))
            _target.ownerEmail.trim().toLowerCase(),
          if (_target.phone.trim().isNotEmpty)
            ...AccountWorkspace.phoneLoginEmailCandidates(
              _target.phone,
              countryDialCode: widget.countryDialCode,
            ),
        };
        for (final ce in authCandidates) {
          try {
            await FirebaseAuthRest.signInWithEmailPassword(
              email: ce,
              password: recalledPw,
            );
            break;
          } catch (_) {}
        }
      }
      // تقييم مبدئي في الخلفية بين الصفحات.
      _assessment = RecoveryScorer.assess(
        target: _target,
        answers: RecoveryAnswers(lastPassword: _lastPasswordCtrl.text),
        passwordMatch: _passwordMatch,
      );
      if (!mounted) return;
      setState(() {
        _busy = false;
        _step = 2;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = AppErrorMapper.toUserFriendlyMessage(e);
      });
    }
  }

  // ── الصفحة 3: أسئلة الملكية ──
  Future<void> _submitOwnershipAnswers() async {
    final answers = RecoveryAnswers(
      lastPassword: _lastPasswordCtrl.text,
      storeName: _storeNameCtrl.text,
      activity: _activityCtrl.text,
      contact: _contactCtrl.text,
    );
    final assessment = RecoveryScorer.assess(
      target: _target,
      answers: answers,
      passwordMatch: _passwordMatch,
    );
    setState(() => _busy = true);
    // إعطاء إحساس بالتقييم الخلفي دون تعطيل الواجهة.
    await Future<void>.delayed(const Duration(milliseconds: 250));
    if (!mounted) return;
    setState(() {
      _assessment = assessment;
      _busy = false;
      _step = 3;
    });
    if (assessment.passed) {
      Sfx.success();
    } else {
      Sfx.error();
    }
  }

  // ── الصفحة 4: كلمة مرور جديدة ──
  Future<void> _saveNewPassword() async {
    final pass = _newPasswordCtrl.text.trim();
    final confirm = _confirmPasswordCtrl.text.trim();
    if (pass.length < 6) {
      setState(() => _error = 'كلمة المرور يجب أن تكون 6 أحرف على الأقل');
      return;
    }
    if (pass != confirm) {
      setState(() => _error = 'كلمتا المرور غير متطابقتين');
      return;
    }
    if (!_assessment.passed) {
      setState(() => _error = 'لم يجتز التحقق — استخدم الدعم الفني.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final url = await _resolveBackend();
      final repo = ref.read(repoProvider);
      final ok = await AccountWorkspace.applyRecoveredPassword(
        backendUrl: url,
        workspaceId: _target.workspaceId,
        newPassword: pass,
        confidenceScore: _assessment.score,
        phone: _target.phone,
        email: _target.ownerEmail,
        repo: repo,
      );
      var authUpdated = false;
      if (ok) {
        final authEmail = _target.ownerEmail.contains('@')
            ? _target.ownerEmail.trim().toLowerCase()
            : (_target.phone.trim().isNotEmpty
                ? AccountWorkspace.internalEmailForPhone(_target.phone)
                : '');
        authUpdated = await FirebaseAuthRest.updateAccountPassword(
          newPassword: pass,
          email: authEmail,
          currentPassword: _lastPasswordCtrl.text.trim(),
          repo: repo,
        );
      }
      if (!mounted) return;
      final applyErr = AccountWorkspace.lastApplyErrorCode;
      setState(() {
        _busy = false;
        _passwordSaved = ok;
        if (ok) {
          _error = null;
          _infoMsg = authUpdated
              ? 'تم تعيين كلمة المرور ومزامنتها في المنشأة والمصادقة بنجاح ✓'
              : 'تم اعتماد كلمة المرور الجديدة في المنشأة السحابية ✓ ويمكنك الدخول بها الآن.';
        } else if (applyErr == 'AUTH_REQUIRED') {
          _error =
              'رفض الخادم تعديل كلمة المرور لعدم توفر مصادقة مالك صالحة (401). استخدم «كود الاسترجاع من الإدارة» أو «رابط البريد الإلكتروني» لتأكيد الملكية.';
        } else {
          _error = 'تعذّر حفظ كلمة المرور ($applyErr) — تحقق من الاتصال وأعد المحاولة.';
        }
      });
      if (ok) {
        Sfx.success();
      } else {
        Sfx.error();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = AppErrorMapper.toUserFriendlyMessage(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(context.tr('استعادة الحساب')),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () {
            if (_step > 0 && !_busy) {
              setState(() {
                _step -= 1;
                _error = null;
              });
            } else {
              Navigator.of(context).maybePop();
            }
          },
        ),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: ListView(
              padding: const EdgeInsets.all(20),
              children: [
                _progress(theme),
                const SizedBox(height: 18),
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 220),
                  child: _stepBody(theme),
                ),
                if (_infoMsg != null) ...[
                  const SizedBox(height: 14),
                  Text(
                    _infoMsg!,
                    style: const TextStyle(color: Colors.green, height: 1.5),
                  ),
                ],
                if (_error != null) ...[
                  const SizedBox(height: 14),
                  Text(
                    _error!,
                    style: TextStyle(color: theme.colorScheme.error, height: 1.5),
                  ),
                ],
                if (_assessment.score > 0) ...[
                  const SizedBox(height: 14),
                  _scoreCard(theme),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _progress(ThemeData theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'الخطوة ${_step + 1} من $kSteps',
          style: theme.textTheme.labelMedium,
        ),
        const SizedBox(height: 6),
        LinearProgressIndicator(value: (_step + 1) / kSteps, minHeight: 6),
      ],
    );
  }

  Widget _field({
    required TextEditingController controller,
    required String label,
    String? hint,
    bool password = false,
    TextInputType? type,
    String? Function(String?)? validator,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: TextFormField(
        controller: controller,
        obscureText: password,
        keyboardType: type,
        validator: validator,
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          border: const OutlineInputBorder(),
        ),
      ),
    );
  }

  Widget _stepBody(ThemeData theme) {
    switch (_step) {
      case 0:
        return Column(
          key: const ValueKey('step0'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: FilterChip(
                    avatar: const Icon(Icons.key_rounded, size: 16),
                    label: Text(context.tr('كود الاسترجاع من الإدارة')),
                    selected: _useSupportCode,
                    onSelected: (s) => setState(() {
                      _useSupportCode = true;
                      _error = null;
                    }),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: FilterChip(
                    avatar: const Icon(Icons.quiz_outlined, size: 16),
                    label: Text(context.tr('معالج الأسئلة الذكي')),
                    selected: !_useSupportCode,
                    onSelected: (s) => setState(() {
                      _useSupportCode = false;
                      _error = null;
                    }),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            if (_useSupportCode) ...[
              const Text(
                'أدخل كود الاسترجاع المكون من 6 أرقام والمزود لك من إدارة النظام والدعم الفني لتعيين كلمة مرورك الجديدة بنفسك.',
                style: TextStyle(fontSize: 12.5, color: Colors.black87, height: 1.45),
              ),
              const SizedBox(height: 14),
              _field(
                controller: _identifierCtrl,
                label: 'البريد أو الهاتف أو معرّف المنشأة',
                hint: 'name@example.com أو 77xxxxxxx أو WS-XXXX',
              ),
              _field(
                controller: _supportCodeCtrl,
                label: 'كود الاسترجاع (6 أرقام) *',
                hint: '123456',
                type: TextInputType.number,
              ),
              _field(
                controller: _newPasswordCtrl,
                label: 'كلمة المرور الجديدة *',
                password: true,
                hint: '6 أحرف على الأقل',
              ),
              _field(
                controller: _confirmPasswordCtrl,
                label: 'تأكيد كلمة المرور الجديدة *',
                password: true,
              ),
              FilledButton.icon(
                onPressed: _busy ? null : _submitSupportCode,
                icon: _busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                      )
                    : const Icon(Icons.check_circle_outline, size: 18),
                label: Text(_busy ? 'جارٍ التحقق والاعتماد...' : 'اعتماد كلمة المرور والدخول'),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: _busy ? null : _openSupportOrEmailRecovery,
                icon: const Icon(Icons.support_agent_outlined, size: 18),
                label: Text(context.tr('طلب كود من الإدارة (واتساب) أو رابط البريد')),
              ),
            ] else ...[
              Text('١) تحديد الحساب', style: theme.textTheme.titleMedium),
              const SizedBox(height: 8),
              const Text('أدخل البريد الإلكتروني أو رقم الهاتف المسجل للمنشأة.'),
              const SizedBox(height: 16),
              _field(
                controller: _identifierCtrl,
                label: 'البريد الإلكتروني أو رقم الهاتف',
                hint: 'name@example.com أو 77xxxxxxx',
              ),
              FilledButton(
                onPressed: _busy ? null : _submitIdentifier,
                child: Text(_busy ? 'جارٍ التحقق…' : 'تحقق من الحساب'),
              ),
              const SizedBox(height: 8),
              TextButton.icon(
                onPressed: _busy ? null : _openSupportOrEmailRecovery,
                icon: const Icon(Icons.support_agent_outlined, size: 18),
                label: Text(context.tr('طلب كود من الدعم أو إرسال رابط بريد إلكتروني')),
              ),
            ],
          ],
        );

      case 1:
        final hasRealEmail = _target.ownerEmail.contains('@') &&
            !AccountWorkspace.isInternalPhoneEmail(_target.ownerEmail);
        return Column(
          key: const ValueKey('step1'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('٢) التحقق الأول', style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            Text('تم تحديد المنشأة بنجاح — أكمل خطوات إثبات الملكية.',
                style: theme.textTheme.bodySmall),
            const SizedBox(height: 12),
            const Text(
              'ما هي آخر كلمة مرور تتذكرها لهذا الحساب؟ '
              '(أو أقرب كلمة كنت تستخدمها)',
            ),
            const SizedBox(height: 16),
            _field(
              controller: _lastPasswordCtrl,
              label: 'آخر كلمة مرور تتذكرها',
              password: true,
            ),
            Row(
              children: [
                TextButton(
                  onPressed: _busy ? null : () => setState(() {
                        _passwordMatch = 0;
                        _infoMsg = null;
                        _step = 2;
                      }),
                  child: const Text('لا أتذكرها'),
                ),
                const Spacer(),
                FilledButton(
                  onPressed: _busy ? null : _submitPasswordRecall,
                  child: Text(_busy ? 'جارٍ التقييم…' : 'التالي'),
                ),
              ],
            ),
            if (hasRealEmail) ...[
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: _busy
                    ? null
                    : () async {
                        setState(() {
                          _busy = true;
                          _error = null;
                          _infoMsg = null;
                        });
                        try {
                          await FirebaseAuthRest.sendPasswordResetEmail(
                              _target.ownerEmail);
                          if (!mounted) return;
                          setState(() {
                            _busy = false;
                            _infoMsg =
                                'تم إرسال رابط إعادة تعيين كلمة المرور إلى ${_target.ownerEmail}.';
                          });
                          Sfx.success();
                        } catch (e) {
                          if (!mounted) return;
                          setState(() {
                            _busy = false;
                            _error = AppErrorMapper.toUserFriendlyMessage(e);
                          });
                          Sfx.error();
                        }
                      },
                icon: const Icon(Icons.email_outlined, size: 18),
                label: Text(context.tr('إرسال رابط الاستعادة إلى البريد الإلكتروني')),
              ),
            ],
          ],
        );

      case 2:
        return Column(
          key: const ValueKey('step2'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('٣) التحقق الثاني — أسئلة الملكية',
                style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            const Text('أجب عن أسئلة المنشأة بدقة، تُقارن ببياناتك السحابية.'),
            const SizedBox(height: 16),
            _field(
              controller: _storeNameCtrl,
              label: 'ما اسم منشأتك المسجل في التطبيق؟',
            ),
            _field(
              controller: _activityCtrl,
              label: 'ما نشاط المنشأة أو عنوانها المسجل؟',
            ),
            _field(
              controller: _contactCtrl,
              label: 'ما رقم الهاتف المسجل للمنشأة؟',
              type: TextInputType.phone,
            ),
            FilledButton(
              onPressed: _busy ? null : _submitOwnershipAnswers,
              child: Text(_busy ? 'جارٍ التقييم الذكي…' : 'تحقق'),
            ),
          ],
        );

      default:
        return Column(
          key: const ValueKey('step3'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              _assessment.passed ? '٤) كلمة مرور جديدة' : 'تعذّر التحقق',
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            if (!_assessment.passed)
              const Text(
                'لم تتطابق الإجابات بما يكفي لاستعادة الحساب. '
                'يلزم تأكيد كلمة مرور حالية أو سابقة أو استخدام رابط الاستعادة عبر البريد الإلكتروني أو التواصل مع الدعم الفني.',
              ),
            if (_assessment.passed && !_passwordSaved) ...[
              _field(
                controller: _newPasswordCtrl,
                label: 'كلمة المرور الجديدة',
                password: true,
              ),
              _field(
                controller: _confirmPasswordCtrl,
                label: 'تأكيد كلمة المرور',
                password: true,
              ),
              FilledButton(
                onPressed: _busy ? null : _saveNewPassword,
                child: Text(_busy ? 'جارٍ الحفظ…' : 'حفظ وتفعيل الدخول'),
              ),
            ],
            if (_passwordSaved) ...[
              Icon(Icons.check_circle,
                  size: 56, color: theme.colorScheme.primary),
              const SizedBox(height: 10),
              const Text(
                'تم تعيين كلمة المرور الجديدة بنجاح. '
                'يمكنك الآن تسجيل الدخول بها من شاشة الدخول.',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: () => Navigator.of(context).maybePop(true),
                child: const Text('الانتقال إلى تسجيل الدخول'),
              ),
            ],
            if (!_assessment.passed) ...[
              OutlinedButton(
                onPressed: () => setState(() {
                  _step = 1;
                  _error = null;
                }),
                child: const Text('إعادة المحاولة'),
              ),
              const SizedBox(height: 10),
              FilledButton.tonalIcon(
                onPressed: _busy ? null : _openSupportOrEmailRecovery,
                icon: const Icon(Icons.support_agent_outlined, size: 18),
                label: Text(context.tr('طلب كود استرجاع من الدعم / رابط البريد')),
              ),
            ],
          ],
        );
    }
  }

  Widget _scoreCard(ThemeData theme) {
    return Card(
      elevation: 0,
      color: theme.colorScheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  _assessment.passed
                      ? Icons.verified_user
                      : Icons.shield_outlined,
                  size: 18,
                  color: _assessment.passed
                      ? Colors.green
                      : theme.colorScheme.error,
                ),
                const SizedBox(width: 8),
                Text(
                  'درجة الموثوقية: ${_assessment.score.toStringAsFixed(0)}/100',
                  style: theme.textTheme.labelLarge,
                ),
              ],
            ),
            const SizedBox(height: 6),
            for (final s in _assessment.signals)
              Text('• $s', style: theme.textTheme.bodySmall),
          ],
        ),
      ),
    );
  }
}
