// (دفعة 58) خطافات واجهة الدردشة والإشعارات — كانت حقولاً static داخل
// LanSyncService قبل اجتثاث طبقة LAN نهائياً. الناقل السحابي يستدعيها
// عند وصول رسالة دردشة أو بلاغ عضوية، و home_shell يضبطها عند الإقلاع.

class RemoteNotifyEvent {
  final String title;
  final String body;
  final String kind;
  final String entityType;
  final String entityId;
  final bool pushExternal;

  const RemoteNotifyEvent({
    required this.title,
    required this.body,
    this.kind = 'info',
    this.entityType = '',
    this.entityId = '',
    this.pushExternal = false,
  });
}

class ChatHooks {
  /// يُستدعى عند وصول رسالة دردشة من قرين (اسم المرسل + النص) —
  /// home_shell يعرض إشعاراً نظامياً + صوتاً + شارة غير مقروء.
  static void Function(String senderName, String body)? onChatMessage;

  /// يُستدعى عند بلاغ عضوية موجه للواجهة (عنوان + نص) — انضمام عضو،
  /// تغيير دور، طرد... يظهر كإشعار منبثق أنيق.
  static void Function(String title, String body)? onMemberNotice;

  /// إشعارات العمليات البعيدة (سجل جرس + دفع خارجي حسب الصلاحيات).
  static void Function(RemoteNotifyEvent event)? onRemoteNotice;

  static final List<RemoteNotifyEvent> _pendingRemoteNotices =
      <RemoteNotifyEvent>[];
  static bool _inScope = false;

  static void beginRemoteNoticeScope() {
    _inScope = true;
    _pendingRemoteNotices.clear();
  }

  static void emitRemoteNotice(RemoteNotifyEvent event) {
    if (_inScope) {
      _pendingRemoteNotices.add(event);
      return;
    }
    onRemoteNotice?.call(event);
  }

  static void commitRemoteNoticeScope() {
    _inScope = false;
    if (_pendingRemoteNotices.isEmpty) return;
    final items = List<RemoteNotifyEvent>.from(_pendingRemoteNotices);
    _pendingRemoteNotices.clear();
    final cb = onRemoteNotice;
    if (cb == null) return;
    for (final ev in items) {
      cb(ev);
    }
  }

  static void discardRemoteNoticeScope() {
    _inScope = false;
    _pendingRemoteNotices.clear();
  }
}
