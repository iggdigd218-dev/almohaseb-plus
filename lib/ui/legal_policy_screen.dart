// مسودة سياسة الخصوصية وشروط الاستخدام (للمراجعة القانونية من قبل المالك قبل النشر في المتاجر).
import 'package:flutter/material.dart';

import '../core/app_version.dart';
import '../core/l10n.dart';
import '../core/theme.dart';

class _LegalSection {
  final String titleAr;
  final String titleEn;
  final String bodyAr;
  final String bodyEn;

  const _LegalSection({
    required this.titleAr,
    required this.titleEn,
    required this.bodyAr,
    required this.bodyEn,
  });
}

const List<_LegalSection> _kPrivacySections = <_LegalSection>[
  _LegalSection(
    titleAr: '1. طبيعة تخزين البيانات',
    titleEn: '1. Data Storage Model',
    bodyAr:
        'يعتمد تطبيق المحاسب بلاس على بنية التخزين المحلي أولاً (Local-First)؛ حيث تُحفظ بيانات المنشأة والعمليات والمخزون محلياً على جهازك في قاعدة بيانات منفصلة لكل منشأة. عند تفعيل المزامنة السحابية، تُزامَن بيانات المنشأة فقط مع الحساب المصرح به ومالكي المنشأة.',
    bodyEn:
        'Almohaseb Plus operates local-first: workspace data, transactions, and inventory are stored locally in an isolated database per workspace. When cloud sync is enabled, only the authorized workspace data syncs with its verified owner and members.',
  ),
  _LegalSection(
    titleAr: '2. البيانات التي يتم استخدامها',
    titleEn: '2. Information Processed',
    bodyAr:
        'قد يعالج التطبيق البريد الإلكتروني ورقم الهاتف لربط هوية المالك أو العضو داخل المنشأة ومنع تكرار الأجهزة، بالإضافة إلى البيانات التجارية والمحاسبية التي يُدخلها المستخدم نفسه طوعياً.',
    bodyEn:
        'The app may process email and phone number strictly to bind owner/member identity inside a workspace and prevent duplicate devices, along with business and accounting data voluntarily entered by the user.',
  ),
  _LegalSection(
    titleAr: '3. عدم بيع أو مشاركة البيانات',
    titleEn: '3. No Sale or Unauthorized Sharing',
    bodyAr:
        'لا يتم بيع بيانات المستخدمين أو العملاء أو الأرصدة المالية لأي طرف ثالث، ولا يتم تضمين أي كلمات مرور أو رموز وصول داخل تقارير التشخيص التي يختار المستخدم مشاركتها مع الدعم الفني.',
    bodyEn:
        'User, customer, and financial data are never sold to third parties. Diagnostic reports voluntarily shared with support automatically redact passwords, tokens, and secret keys.',
  ),
  _LegalSection(
    titleAr: '4. النسخ الاحتياطي والتحكم الكامل',
    titleEn: '4. Backups & User Control',
    bodyAr:
        'يمكن للمستخدم تصدير نسخة احتياطية كاملة بصيغة .nexora في أي وقت أو حذف منشأته وفق الصلاحيات المعتمدة. كما يتحكم المستخدم بالكامل في ربط أو فصل النسخ التلقائي على Google Drive.',
    bodyEn:
        'Users may export a full .nexora backup at any time or delete their workspace subject to permissions. Users retain full control over connecting or disconnecting automated Google Drive backups.',
  ),
];

const List<_LegalSection> _kTermsSections = <_LegalSection>[
  _LegalSection(
    titleAr: '1. استخدام التطبيق والالتزام المحاسبي',
    titleEn: '1. Acceptable Use & Accounting Responsibility',
    bodyAr:
        'يتحمل المستخدم ومدير المنشأة مسؤولية صحة البيانات المالية والضريبية والمخزنية المُدخلة، وكذلك التحقق من التقارير النهائية قبل اعتمادها في أي إقرارات رسمية.',
    bodyEn:
        'The user and workspace manager are responsible for the accuracy of entered financial, tax, and inventory records, and for reviewing final reports prior to any official filing.',
  ),
  _LegalSection(
    titleAr: '2. أمان الحساب والأجهزة',
    titleEn: '2. Account & Device Security',
    bodyAr:
        'يجب الحفاظ على سرية بيانات الدخول، وتفعيل قفل الجهاز أو البصمة، وعدم مشاركة حساب المالك مع أطراف غير مصرح لها. يُنصح بتعيين صلاحيات دقيقة لكل موظف.',
    bodyEn:
        'Users must safeguard login credentials, enable device lock/biometrics, and avoid sharing owner accounts. Assigning minimal role permissions to each staff member is recommended.',
  ),
  _LegalSection(
    titleAr: '3. النسخ الاحتياطي والاستعادة',
    titleEn: '3. Backups & Recovery',
    bodyAr:
        'يُوصى بالاحتفاظ بنسخ احتياطية دورية خارج الجهاز بصيغة .nexora لحماية السجلات من تلف الجهاز أو فقدانه.',
    bodyEn:
        'Keeping periodic off-device .nexora backups is recommended to protect business records against device loss or hardware failure.',
  ),
  _LegalSection(
    titleAr: '4. التحديثات الرسمية',
    titleEn: '4. Official Updates',
    bodyAr:
        'لأمانك، لا تثبّت التحديثات إلا من المصادر الرسمية المعتمدة داخل التطبيق (نطاقات HTTPS الموثقة فقط).',
    bodyEn:
        'For your safety, install updates exclusively from the official verified sources linked inside the app (allowlisted HTTPS origins only).',
  ),
];

class LegalPolicyScreen extends StatelessWidget {
  const LegalPolicyScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final isEn = context.l10n.isEn;
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: Text(
            context.tr(
              'سياسة الخصوصية والشروط',
              'Privacy Policy & Terms',
            ),
          ),
          bottom: TabBar(
            tabs: [
              Tab(text: context.tr('سياسة الخصوصية', 'Privacy Policy')),
              Tab(text: context.tr('شروط الاستخدام', 'Terms of Use')),
            ],
          ),
        ),
        body: TabBarView(
          children: [
            _PolicyTab(
              sections: _kPrivacySections,
              isEn: isEn,
              draftNotice: context.tr(
                'مسودة أولية للمراجعة القانونية من المالك — الإصدار $kAppVersion',
                'Initial draft for owner legal review — Version $kAppVersion',
              ),
            ),
            _PolicyTab(
              sections: _kTermsSections,
              isEn: isEn,
              draftNotice: context.tr(
                'مسودة أولية للمراجعة القانونية من المالك — الإصدار $kAppVersion',
                'Initial draft for owner legal review — Version $kAppVersion',
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PolicyTab extends StatelessWidget {
  final List<_LegalSection> sections;
  final bool isEn;
  final String draftNotice;

  const _PolicyTab({
    required this.sections,
    required this.isEn,
    required this.draftNotice,
  });

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
      children: [
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: AppColors.primarySoftOf(context),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: AppColors.primaryOf(context).withValues(alpha: 0.25),
            ),
          ),
          child: Row(
            children: [
              Icon(
                Icons.info_outline_rounded,
                size: 18,
                color: AppColors.primaryOf(context),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  draftNotice,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: AppColors.primaryOf(context),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        for (final s in sections)
          Card(
            margin: const EdgeInsets.only(bottom: 10),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    isEn ? s.titleEn : s.titleAr,
                    style: const TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 13.5,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    isEn ? s.bodyEn : s.bodyAr,
                    style: TextStyle(
                      fontSize: 12.8,
                      height: 1.6,
                      color: AppColors.text2Of(context),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
