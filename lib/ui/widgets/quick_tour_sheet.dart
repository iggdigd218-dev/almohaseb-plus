// جولة إرشادية قصيرة (4 بطاقات) تُعرض مرة واحدة عند أول استخدام، ويمكن إعادة فتحها من الإعدادات.
import 'package:flutter/material.dart';

import '../../core/l10n.dart';
import '../../core/theme.dart';

class _TourStep {
  final IconData icon;
  final Color color;
  final String titleAr;
  final String titleEn;
  final String bodyAr;
  final String bodyEn;

  const _TourStep({
    required this.icon,
    required this.color,
    required this.titleAr,
    required this.titleEn,
    required this.bodyAr,
    required this.bodyEn,
  });
}

const List<_TourStep> _kTourSteps = <_TourStep>[
  _TourStep(
    icon: Icons.account_balance_wallet_outlined,
    color: Color(0xFF0284C7),
    titleAr: 'الحسابات والديون بدقة كاملة',
    titleEn: 'Accurate Accounts & Debts',
    bodyAr:
        'سجّل العملاء والموردين والعمليات المالية بعملات متعددة، مع بحث ذكي يتجاهل الهمزات والتاء المربوطة والأرقام العربية.',
    bodyEn:
        'Track customers, suppliers, and multi-currency transactions with smart search that normalizes Arabic letters and numerals.',
  ),
  _TourStep(
    icon: Icons.point_of_sale_rounded,
    color: Color(0xFF059669),
    titleAr: 'نقطة البيع والمخزون الفوري',
    titleEn: 'Fast POS & Live Inventory',
    bodyAr:
        'أصدر فواتير المبيعات والمشتريات وراقب الكميات والأرباح والتنبيهات مباشرة حتى بدون اتصال بالإنترنت.',
    bodyEn:
        'Create sales and purchase invoices while tracking stock, profits, and alerts instantaneously — even offline.',
  ),
  _TourStep(
    icon: Icons.restore_rounded,
    color: Color(0xFFD97706),
    titleAr: 'أمان تام: تراجع ونسخ احتياطي',
    titleEn: 'Built-In Safety: Undo & Backups',
    bodyAr:
        'بعد أي حذف يظهر زر «تراجع» للاسترجاع الفوري، مع سلة مهملات ونسخ احتياطي آمن بصيغة .nexora.',
    bodyEn:
        'After any deletion an "Undo" action restores records immediately, backed by Trash and safe .nexora snapshots.',
  ),
  _TourStep(
    icon: Icons.support_agent_rounded,
    color: Color(0xFF7C3AED),
    titleAr: 'الدعم السريع والإعدادات',
    titleEn: 'Quick Support & Help',
    bodyAr:
        'يمكنك الوصول في أي وقت إلى الأسئلة الشائعة، سياسة الخصوصية، أو «بلّغ عن مشكلة» لإرسال تقرير تقني مُنقّى من الأسرار.',
    bodyEn:
        'Access FAQ, Privacy Policy, or "Report a Problem" anytime in Settings to share a secret-redacted diagnostic report.',
  ),
];

Future<void> showQuickTourSheet(BuildContext context) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => const _QuickTourSheet(),
  );
}

class _QuickTourSheet extends StatefulWidget {
  const _QuickTourSheet();

  @override
  State<_QuickTourSheet> createState() => _QuickTourSheetState();
}

class _QuickTourSheetState extends State<_QuickTourSheet> {
  final PageController _pageCtrl = PageController();
  int _index = 0;

  @override
  void dispose() {
    _pageCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isEn = context.l10n.isEn;
    final isLast = _index == _kTourSteps.length - 1;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(context.tr('تخطي', 'Skip')),
              ),
            ),
            SizedBox(
              height: 220,
              child: PageView.builder(
                controller: _pageCtrl,
                itemCount: _kTourSteps.length,
                onPageChanged: (i) => setState(() => _index = i),
                itemBuilder: (ctx, i) {
                  final step = _kTourSteps[i];
                  return Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        width: 68,
                        height: 68,
                        decoration: BoxDecoration(
                          color: step.color.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Icon(step.icon, size: 34, color: step.color),
                      ),
                      const SizedBox(height: 18),
                      Text(
                        isEn ? step.titleEn : step.titleAr,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        child: Text(
                          isEn ? step.bodyEn : step.bodyAr,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 13,
                            height: 1.55,
                            color: AppColors.text2Of(ctx),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: List.generate(_kTourSteps.length, (i) {
                final active = i == _index;
                return AnimatedContainer(
                  duration: const Duration(milliseconds: 220),
                  margin: const EdgeInsets.symmetric(horizontal: 4),
                  width: active ? 22 : 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: active
                        ? AppColors.primaryOf(context)
                        : AppColors.text2Of(context).withValues(alpha: 0.25),
                    borderRadius: BorderRadius.circular(4),
                  ),
                );
              }),
            ),
            const SizedBox(height: 18),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: () {
                  if (isLast) {
                    Navigator.pop(context);
                  } else {
                    _pageCtrl.nextPage(
                      duration: const Duration(milliseconds: 260),
                      curve: Curves.easeOutCubic,
                    );
                  }
                },
                child: Text(
                  isLast
                      ? context.tr('ابدأ الاستخدام', 'Get Started')
                      : context.tr('التالي', 'Next'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
