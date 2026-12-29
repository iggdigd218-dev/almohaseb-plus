// سياسة «مهلة التعديل الذاتي للعضو» (Self-Edit Grace Window).
// تسمح للعضو/الكاشير بتعديل العمليات التي أنشأها هو فقط خلال مهلة محددة
// (افتراضياً: ساعتان = 120 دقيقة) وبشرط عدم إقفال الوردية، مع منع الحذف
// والعمليات الحساسة (مرتجعات، سندات معتمدة، تسويات) وحفظ سجل تدقيق كامل.
library;

/// مفتاح الإعداد في جدول settings لتحديد المهلة بالدقائق (0 = معطّل).
const String kMemberSelfEditGraceMinutesKey =
    'policy.memberSelfEditGraceMinutes';

/// القيمة الافتراضية المعتمدة: ساعتان (120 دقيقة).
const int kDefaultMemberSelfEditGraceMinutes = 120;

/// الخيارات القياسية المتاحة للمدير.
const List<int> kMemberSelfEditGraceOptions = <int>[0, 15, 30, 60, 120];

/// أنواع المستندات الحساسة المستثناة من التعديل الذاتي للعضو.
const Set<String> kSelfEditBlockedDocKinds = <String>{
  'purchase_return',
  'sale_return',
  'sale_return_credit',
  'purchase_payment',
  'sale_payment',
  'voucher',
  'settlement',
  'opening',
  'opening_balance',
};

/// يحلّل قيمة المهلة من الإعدادات بأمان (فارغ => 120 دقيقة، سالب => 0).
int parseMemberSelfEditGraceMinutes(String? raw) {
  final t = (raw ?? '').trim();
  if (t.isEmpty) return kDefaultMemberSelfEditGraceMinutes;
  final parsed = int.tryParse(t);
  if (parsed == null) return kDefaultMemberSelfEditGraceMinutes;
  if (parsed <= 0) return 0;
  return parsed > 1440 ? 1440 : parsed;
}

/// تسمية عربية مختصرة وواضحة لخيار المهلة.
String formatSelfEditGraceLabel(int minutes) {
  if (minutes <= 0) return 'معطّل (المدير فقط)';
  if (minutes == 60) return 'ساعة واحدة';
  if (minutes == 120) return 'ساعتان';
  return '$minutes دقيقة';
}

/// نتيجة فحص أهلية العضو لتعديل عمليته الخاصة.
class SelfEditEvaluation {
  final bool allowed;
  final String reasonCode;
  final String message;
  final int remainingMinutes;

  const SelfEditEvaluation.allow({required this.remainingMinutes})
      : allowed = true,
        reasonCode = 'ok',
        message = '';

  const SelfEditEvaluation.deny(this.reasonCode, this.message)
      : allowed = false,
        remainingMinutes = 0;
}

/// تقييم حتمي وقابل للاختبار لأهلية العضو لتعديل عملية قائمة.
SelfEditEvaluation evaluateMemberSelfEdit({
  required int graceMinutes,
  required int? createdByUserId,
  required int? currentUserId,
  required DateTime createdAt,
  required bool isShiftClosed,
  String docKind = '',
  String originalTxId = '',
  String deletedAt = '',
  DateTime? now,
}) {
  if (deletedAt.trim().isNotEmpty) {
    return const SelfEditEvaluation.deny(
      'tx_deleted',
      'لا يمكن تعديل عملية محذوفة.',
    );
  }
  if (graceMinutes <= 0) {
    return const SelfEditEvaluation.deny(
      'grace_disabled',
      'سياسة المنشأة لا تسمح بتعديل العمليات إلا لصاحب صلاحية التعديل أو المدير.',
    );
  }
  if (currentUserId == null ||
      createdByUserId == null ||
      currentUserId != createdByUserId) {
    return const SelfEditEvaluation.deny(
      'not_owner_of_tx',
      'يمكنك تعديل العمليات التي أنشأتها أنت فقط.',
    );
  }
  if (isShiftClosed) {
    return const SelfEditEvaluation.deny(
      'shift_closed',
      'لا يمكن تعديل العملية بعد إقفال الوردية.',
    );
  }
  final normKind = docKind.trim().toLowerCase();
  if (kSelfEditBlockedDocKinds.contains(normKind) ||
      originalTxId.trim().isNotEmpty) {
    return const SelfEditEvaluation.deny(
      'sensitive_doc_kind',
      'لا يمكن تعديل المرتجعات أو السندات أو التسويات إلا عبر المدير.',
    );
  }
  final refNow = now ?? DateTime.now();
  final elapsed = refNow.difference(createdAt);
  final maxDur = Duration(minutes: graceMinutes);
  if (elapsed > maxDur) {
    return SelfEditEvaluation.deny(
      'grace_expired',
      'انتهت مهلة التعديل الذاتي (${formatSelfEditGraceLabel(graceMinutes)}) — تواصل مع المدير لتعديل العملية.',
    );
  }
  final remaining = ((maxDur - elapsed).inSeconds / 60).ceil().clamp(1, graceMinutes);
  return SelfEditEvaluation.allow(remainingMinutes: remaining);
}
