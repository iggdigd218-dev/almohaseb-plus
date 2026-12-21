// كاشف/حلّال التعارضات الذكي — مبدأ Last-Write-Wins (اعتماد الأحدث وحذف القديم).
// يضمن استمرار المزامنة بدون توقف وحسم أي تفاوت بين الأجهزة تلقائياً وحتمياً.
import 'operation.dart';

class ConflictResolver {
  /// يقرر هل تُطبَّق العملية الواردة على الكيان المحلي (`true` = تطبيق، `false` = تجاهل)
  /// وفق مبدأ الحسم الذكي Last-Write-Wins (اعتماد الأحدث وحذف القديم).
  bool decide({
    required SyncOperation incoming,
    required bool exists,
    required int localVersion,
    required SyncOperation? localLatest,
  }) {
    // 1. Idempotency: نفس العملية برقمها مسجلة محلياً -> تجاهل مكرر
    if (localLatest != null && localLatest.id == incoming.id) {
      return false;
    }

    final inServerMs = incoming.serverTimeMs;
    final locServerMs = localLatest?.serverTimeMs ?? 0;
    final tIn = inServerMs > 0
        ? inServerMs
        : (DateTime.tryParse(incoming.timestamp)?.millisecondsSinceEpoch ??
            (DateTime.tryParse(incoming.deviceTime)?.millisecondsSinceEpoch ??
                0));
    final tLocal = locServerMs > 0
        ? locServerMs
        : (DateTime.tryParse(localLatest?.timestamp ?? '')
                ?.millisecondsSinceEpoch ??
            (DateTime.tryParse(localLatest?.deviceTime ?? '')
                    ?.millisecondsSinceEpoch ??
                0));
    final sameOriginDevice = localLatest != null &&
        incoming.deviceId.isNotEmpty &&
        localLatest.deviceId == incoming.deviceId;

    // 2. الكيان غير موجود محلياً
    if (!exists) {
      if (incoming.opType == OpKind.delete_) {
        // حذف لكيان غير موجود أصلاً -> لا نطبّق حذفاً على صف غائب (تُحفظ شاهدته في operations لمنع الإحياء المتأخر)
        return false;
      }
      if (localLatest != null && localLatest.opType == OpKind.delete_) {
        final isExplicitRestore = incoming.opType == OpKind.restore ||
            '${incoming.payload['restore_op_id'] ?? ''}'.trim().isNotEmpty;
        if (!isExplicitRestore) {
          // منع إحياء السجلات المحذوفة (Tombstone Resurrection) بسبب فرق ساعات الأجهزة:
          // لا يُعاد إنشاء سجل محذوف إلا عبر عملية restore صريحة.
          return false;
        }
      }
      if (incoming.opType == OpKind.create) {
        return true;
      }
      // عملية تعديل لكيان غير موجود: إن توفرت بيانات كافية ننشئه محلياً (اعتماد الأحدث)
      return incoming.payload.isNotEmpty;
    }

    // 3. الكيان موجود محلياً: الحسم الموحّد والحتمي (M4):
    // إذا كانت العمليتان من نفس الجهاز المصدر، فرقم الإصدار (version) هو الساعة السببية الأدق حتى لو تذبذب ترتيب الرفع.
    if (sameOriginDevice && incoming.version != localVersion) {
      return incoming.version > localVersion;
    }

    if (inServerMs > 0 && locServerMs > 0) {
      if (incoming.version != localVersion) {
        if (inServerMs != locServerMs) {
          return inServerMs > locServerMs;
        }
        return incoming.version > localVersion;
      }
      if (inServerMs != locServerMs) {
        return inServerMs > locServerMs;
      }
      final localDevId = localLatest?.deviceId ?? '';
      if (localDevId.isNotEmpty && localDevId == incoming.deviceId) {
        return true;
      }
      return incoming.deviceId.compareTo(localDevId) <= 0;
    }

    // مسار عدم اكتمال server_time في أحد الطرفين:
    // حماية صارمة: لا يُسمح لرسالة مصالحة جماعية (__reconciled) بلا وقت خادم
    // موثق أو بساعة جوال فقط أن تطمس رصيداً محلياً موثقاً بوقت خادم (server_time).
    if (locServerMs > 0 &&
        inServerMs == 0 &&
        incoming.payload['__reconciled'] == true) {
      return false;
    }
    // نقارن الطابع الزمني أولاً حتى لا يتفوق version مستقل لجهاز قديم على تعديل أحدث،
    // وعند التساوي التام في نفس الملي ثانية نعتمد الحذف أولاً ثم version كفاصل تعادل.
    if (tIn != tLocal) {
      return tIn > tLocal;
    }
    if (incoming.opType == OpKind.delete_ &&
        localLatest?.opType != OpKind.delete_) {
      return true;
    }
    if (localLatest?.opType == OpKind.delete_ &&
        incoming.opType != OpKind.delete_ &&
        incoming.opType != OpKind.restore) {
      return false;
    }
    if (incoming.version != localVersion) {
      return incoming.version > localVersion;
    }

    final localDevId = localLatest?.deviceId ?? '';
    if (localDevId.isNotEmpty && localDevId == incoming.deviceId) {
      return true;
    }
    return incoming.deviceId.compareTo(localDevId) <= 0;
  }
}
