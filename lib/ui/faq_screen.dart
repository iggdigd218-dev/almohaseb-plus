// شاشة «الأسئلة الشائعة» (FAQ) — قابلة للبحث العربي الذكي وتدعم العربية والإنجليزية.
import 'package:flutter/material.dart';

import '../core/format.dart';
import '../core/l10n.dart';
import '../core/theme.dart';

class _FaqEntry {
  final String categoryAr;
  final String categoryEn;
  final String questionAr;
  final String questionEn;
  final String answerAr;
  final String answerEn;

  const _FaqEntry({
    required this.categoryAr,
    required this.categoryEn,
    required this.questionAr,
    required this.questionEn,
    required this.answerAr,
    required this.answerEn,
  });
}

const List<_FaqEntry> _kFaqEntries = <_FaqEntry>[
  _FaqEntry(
    categoryAr: 'البداية والمنشأة',
    categoryEn: 'Getting Started',
    questionAr: 'هل يعمل التطبيق بدون اتصال بالإنترنت؟',
    questionEn: 'Does the app work offline?',
    answerAr:
        'نعم، التطبيق مصمم بنمط التخزين المحلي أولاً (Local-First)؛ يمكنك تسجيل المبيعات والمشتريات والقيود وإدارة المخزون بلا إنترنت، وتتم المزامنة تلقائياً عند توفر الاتصال.',
    answerEn:
        'Yes. The app is built local-first: you can record sales, purchases, ledger entries, and manage inventory offline, and sync resumes automatically when online.',
  ),
  _FaqEntry(
    categoryAr: 'البداية والمنشأة',
    categoryEn: 'Getting Started',
    questionAr: 'كيف أضيف موظفاً أو شريكاً إلى نفس المنشأة؟',
    questionEn: 'How do I add an employee or partner to my workspace?',
    answerAr:
        'من الإعدادات افتح قسم المستخدمين والصلاحيات، ثم أضف العضو ببريده الإلكتروني ورقم هاتفه وحدد صلاحياته بدقة (بيع، مشتريات، تقارير، حذف...).',
    answerEn:
        'From Settings open Users & Permissions, then add the member with their email and phone number and assign exact permissions (sales, purchases, reports, delete, etc.).',
  ),
  _FaqEntry(
    categoryAr: 'النسخ الاحتياطي',
    categoryEn: 'Backups',
    questionAr: 'كيف أحفظ نسخة احتياطية آمنة من بياناتي؟',
    questionEn: 'How do I keep a safe backup of my data?',
    answerAr:
        'افتح شاشة النسخ الاحتياطي وأنشئ نسخة بصيغة .nexora. يقوم التطبيق تلقائياً بدمج البيانات المؤقتة قبل الضغط، ويمكنك أيضاً تفعيل النسخ التلقائي إلى Google Drive.',
    answerEn:
        'Open Backups and export a .nexora snapshot. The app safely compacts temporary database files before archiving, and you can also enable automated Google Drive backups.',
  ),
  _FaqEntry(
    categoryAr: 'الحذف والاسترجاع',
    categoryEn: 'Delete & Restore',
    questionAr: 'حذفت عملية أو صنفاً أو حساباً بالخطأ، كيف أسترجعه؟',
    questionEn: 'I accidentally deleted an item, account, or transaction. How do I restore it?',
    answerAr:
        'اضغط فوراً على زر «تراجع» الذي يظهر أسفل الشاشة بعد الحذف، أو افتح «سلة المهملات» لاسترجاع السجل في أي وقت مع تحديث الأرصدة تلقائياً.',
    answerEn:
        'Tap the "Undo" button shown immediately after deletion, or open Trash to restore the record at any time while balances update automatically.',
  ),
  _FaqEntry(
    categoryAr: 'البحث والتقارير',
    categoryEn: 'Search & Reports',
    questionAr: 'هل يتجاهل البحث الهمزات والتاء المربوطة؟',
    questionEn: 'Does search normalize Arabic letters and numerals?',
    answerAr:
        'نعم، محرك البحث الذكي يوحّد الهمزات (أ/إ/آ → ا)، والتاء المربوطة (ة → ه)، والياء والألف المقصورة (ى/ئ → ي)، ويحوّل الأرقام العربية للإنجليزية تلقائياً.',
    answerEn:
        'Yes. Smart search normalizes Arabic hamza variants, taa marbuta, diacritics, and Arabic/Persian digits across accounts, transactions, vouchers, inventory, and purchases.',
  ),
  _FaqEntry(
    categoryAr: 'التحديثات والأمان',
    categoryEn: 'Updates & Security',
    questionAr: 'كيف أتأكد أنني أستخدم أحدث إصدار رسمي؟',
    questionEn: 'How do I verify I am running the latest official version?',
    answerAr:
        'من الإعدادات افتح قسم التحديثات واضغط «التحقق من التحديثات». يتم التحقق من كل رابط تحديث عبر قائمة المصادر الرسمية المشفّرة HTTPS فقط.',
    answerEn:
        'From Settings open Updates and tap "Check for Updates". Every update link is validated against the official encrypted HTTPS allowlist only.',
  ),
  _FaqEntry(
    categoryAr: 'التحديثات والأمان',
    categoryEn: 'Updates & Security',
    questionAr: 'لماذا لا يستطيع الموظف تسجيل الخروج مباشرة من جهازه؟',
    questionEn: 'Why does a staff member need manager approval to sign out?',
    answerAr:
        'لحماية سلامة البيانات ومنع فقدان العمليات غير المتزامنة، يُرسل طلب خروج الموظف إلى المدير للموافقة عليه أولاً قبل إغلاق الجلسة ومسح المفاتيح المحلية.',
    answerEn:
        'To protect data integrity and avoid losing unsynced operations, staff sign-out requests are sent to the manager for approval before closing the session and clearing local keys.',
  ),
  _FaqEntry(
    categoryAr: 'الدعم الفني',
    categoryEn: 'Support',
    questionAr: 'كيف أبلّغ عن مشكلة تقنية بسرعة؟',
    questionEn: 'How do I quickly report a technical issue?',
    answerAr:
        'من قسم «الدعم والمساعدة» في الإعدادات اضغط «بلّغ عن مشكلة». يقوم التطبيق بإعداد تقرير تشخيصي مُنقّى من أي كلمات مرور أو رموز سرية لتشاركه مع الدعم الفني مباشرة.',
    answerEn:
        'From "Support & Help" in Settings tap "Report a Problem". The app generates a diagnostic summary redacted of all passwords and tokens to share directly with support.',
  ),
];

class FaqScreen extends StatefulWidget {
  const FaqScreen({super.key});

  @override
  State<FaqScreen> createState() => _FaqScreenState();
}

class _FaqScreenState extends State<FaqScreen> {
  final TextEditingController _searchCtrl = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isEn = context.l10n.isEn;
    final filtered = _kFaqEntries.where((entry) {
      if (_query.trim().isEmpty) return true;
      final hay = isEn
          ? '${entry.categoryEn} ${entry.questionEn} ${entry.answerEn}'
          : '${entry.categoryAr} ${entry.questionAr} ${entry.answerAr}';
      return Fmt.smartContains(hay, _query);
    }).toList(growable: false);

    return Scaffold(
      appBar: AppBar(
        title: Text(context.tr('الأسئلة الشائعة', 'FAQ')),
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: TextField(
              controller: _searchCtrl,
              decoration: InputDecoration(
                hintText: context.tr(
                  'ابحث في الأسئلة الشائعة...',
                  'Search frequently asked questions...',
                ),
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: _query.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.close_rounded),
                        onPressed: () {
                          _searchCtrl.clear();
                          setState(() => _query = '');
                        },
                      )
                    : null,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                isDense: true,
              ),
              onChanged: (v) => setState(() => _query = v),
            ),
          ),
          Expanded(
            child: filtered.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        context.tr(
                          'لا توجد نتائج مطابقة لبحثك.',
                          'No matching questions found.',
                        ),
                        style: TextStyle(color: AppColors.text2Of(context)),
                      ),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                    itemCount: filtered.length,
                    itemBuilder: (ctx, i) {
                      final entry = filtered[i];
                      return Card(
                        margin: const EdgeInsets.only(bottom: 8),
                        clipBehavior: Clip.antiAlias,
                        child: ExpansionTile(
                          tilePadding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 4,
                          ),
                          childrenPadding: const EdgeInsets.fromLTRB(
                            14,
                            0,
                            14,
                            14,
                          ),
                          title: Text(
                            isEn ? entry.questionEn : entry.questionAr,
                            style: const TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 13.5,
                            ),
                          ),
                          subtitle: Padding(
                            padding: const EdgeInsets.only(top: 2),
                            child: Text(
                              isEn ? entry.categoryEn : entry.categoryAr,
                              style: TextStyle(
                                fontSize: 11,
                                color: AppColors.primaryOf(ctx),
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          children: [
                            Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: Text(
                                isEn ? entry.answerEn : entry.answerAr,
                                style: TextStyle(
                                  fontSize: 13,
                                  height: 1.55,
                                  color: AppColors.text2Of(ctx),
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
