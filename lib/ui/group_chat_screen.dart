// دردشة المجموعة: قناة تواصل بين أجهزة المجموعة فقط (وليس مع العملاء).
//
//  - متاحة لكل جهاز مقترن حتى بلا صلاحيات — يتواصل بها العضو مع المدير
//    وبقية الأجهزة (ملاحظة دائمة أعلى الشاشة توضح ذلك).
//  - أعلى الشاشة شريط بأسماء الأجهزة بخط صغير وبجانب كل اسم شارة ملونة:
//    أخضر = متصل، رمادي = غير متصل، أحمر = موقوف من المدير،
//    برتقالي = حسابه معلق (لم يعين له المدير مستخدماً بعد).
//  - الأجهزة المطرودة تُخفى نهائياً من الشريط والدردشة.
//  - الرسائل تُزامن فورياً عبر LAN مثل أي عملية (EntityKind.message).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/chat_media.dart';
import '../core/media_paths.dart';
import '../core/format.dart';
import '../core/models.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import '../data/sync/sync_activity.dart';
import 'widgets.dart';
import '../core/l10n.dart';

class GroupChatScreen extends ConsumerStatefulWidget {
  final bool embedded;
  final Future<bool> Function(String type, String id)? onOpenEntity;
  const GroupChatScreen({
    super.key,
    this.embedded = false,
    this.onOpenEntity,
  });

  @override
  ConsumerState<GroupChatScreen> createState() => _GroupChatScreenState();
}

class _GroupChatScreenState extends ConsumerState<GroupChatScreen> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  Timer? _ticker;
  StreamSubscription<int>? _bus;
  bool _sending = false;
  Map<String, String>? _pendingRef;

  @override
  void initState() {
    super.initState();
    // تحديث دوري + فوري عند أي نشاط مزامنة (وصول رسالة من جهاز آخر).
    _ticker = Timer.periodic(const Duration(seconds: 4), (_) => _refresh());
    _bus = SyncActivityBus.instance.stream.listen((_) => _refresh());
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _bus?.cancel();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _refresh() {
    if (!mounted) return;
    ref.invalidate(groupMessagesProvider);
    ref.invalidate(groupPeersProvider);
  }

  Future<void> _send() async {
    final typed = _input.text.trim();
    final pending = _pendingRef;
    if ((typed.isEmpty && pending == null) || _sending) return;
    final body = typed.isNotEmpty
        ? typed
        : '📌 ${pending!['ref_title'] ?? 'إشارة لسجل'}';
    final payload = pending == null ? '' : jsonEncode(pending);
    setState(() => _sending = true);
    try {
      await ref.read(repoProvider).sendGroupMessage(body, payload: payload);
      _input.clear();
      if (mounted) setState(() => _pendingRef = null);
      Sfx.click();
      _refresh();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      if (_scroll.hasClients) {
        _scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      }
    } catch (e) {
      if (mounted) showSnack(context, 'تعذّر الإرسال: $e', error: true);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _pickEntityReference() async {
    if (_sending) return;
    Sfx.tap();
    final repo = ref.read(repoProvider);
    final initial = await repo.searchChatReferences('');
    if (!mounted) return;
    final picked = await showModalBottomSheet<Map<String, String>>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) {
        var q = '';
        var results = initial;
        var loading = false;
        return StatefulBuilder(
          builder: (ctx, setModalState) => SafeArea(
            child: SizedBox(
              height: MediaQuery.sizeOf(ctx).height * 0.72,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      ctx.tr('الإشارة إلى عملية أو حساب أو صنف'),
                      style: const TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      autofocus: true,
                      decoration: InputDecoration(
                        hintText: ctx.tr('ابحث باسم عميل، صنف، وصف عملية، أو رقم...'),
                        prefixIcon: const Icon(Icons.search, size: 20),
                        isDense: true,
                        suffixIcon: loading
                            ? const Padding(
                                padding: EdgeInsets.all(10),
                                child: SizedBox(
                                  width: 16,
                                  height: 16,
                                  child:
                                      CircularProgressIndicator(strokeWidth: 2),
                                ),
                              )
                            : null,
                      ),
                      onChanged: (val) async {
                        q = val;
                        setModalState(() => loading = true);
                        final r = await repo.searchChatReferences(q);
                        if (!ctx.mounted) return;
                        setModalState(() {
                          results = r;
                          loading = false;
                        });
                      },
                    ),
                    const SizedBox(height: 8),
                    Expanded(
                      child: results.isEmpty
                          ? Center(
                              child: Text(ctx.tr('لا توجد نتائج مطابقة')),
                            )
                          : ListView.separated(
                              itemCount: results.length,
                              separatorBuilder: (_, __) =>
                                  const Divider(height: 1),
                              itemBuilder: (_, i) {
                                final item = results[i];
                                final type = item['ref_type'] ?? '';
                                final (icon, color) = switch (type) {
                                  'tx' => (
                                      Icons.receipt_long_outlined,
                                      AppColors.primaryOf(ctx)
                                    ),
                                  'account' => (
                                      Icons.person_outline,
                                      AppColors.infoOf(ctx)
                                    ),
                                  'item' => (
                                      Icons.inventory_2_outlined,
                                      AppColors.teal
                                    ),
                                  'voucher' => (
                                      Icons.description_outlined,
                                      AppColors.violetOf(ctx)
                                    ),
                                  _ => (
                                      Icons.link,
                                      AppColors.primaryOf(ctx)
                                    ),
                                };
                                return ListTile(
                                  dense: true,
                                  leading: CircleAvatar(
                                    radius: 17,
                                    backgroundColor:
                                        color.withValues(alpha: 0.12),
                                    child: Icon(icon, size: 18, color: color),
                                  ),
                                  title: Text(
                                    item['ref_title'] ?? '',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w700,
                                      fontSize: 13.5,
                                    ),
                                  ),
                                  subtitle: Text(
                                    item['ref_subtitle'] ?? '',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 11.5),
                                  ),
                                  onTap: () => Navigator.pop(ctx, item),
                                );
                              },
                            ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
    if (picked != null && mounted) {
      setState(() => _pendingRef = picked);
    }
  }

  Future<void> _pickAttachment() async {
    if (_sending) return;
    final st = ref.read(settingsProvider).valueOrNull ?? const <String, String>{};
    final allowCloudMedia = (st['allow_cloud_media_sync'] ?? '0') == '1';
    if (!allowCloudMedia) {
      showSnack(
        context,
        'إرسال الوسائط والملفات معطّل افتراضياً من إدارة النظام لتوفير المساحة السحابية — تبقى الرسائل النصية مفعّلة.',
      );
      return;
    }
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (_) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            ListTile(
              leading: Icon(Icons.image_outlined,
                  color: AppColors.greenOf(context)),
              title: Text(context.tr('صورة')),
              onTap: () => Navigator.pop(context, 'image'),
            ),
            ListTile(
              leading: Icon(Icons.videocam_outlined,
                  color: AppColors.violetOf(context)),
              title: Text(context.tr('فيديو')),
              onTap: () => Navigator.pop(context, 'video'),
            ),
            ListTile(
              leading:
                  Icon(Icons.attach_file, color: AppColors.infoOf(context)),
              title: Text(context.tr('ملف')),
              onTap: () => Navigator.pop(context, 'file'),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    try {
      final res = await FilePicker.platform.pickFiles(
        type: switch (choice) {
          'image' => FileType.image,
          'video' => FileType.video,
          _ => FileType.any,
        },
        withData: true,
      );
      if (res == null || res.files.isEmpty || !mounted) return;
      final f = res.files.single;
      final bytes = f.bytes ??
          (f.path != null ? await File(f.path!).readAsBytes() : null);
      if (bytes == null) {
        if (mounted) showSnack(context, 'تعذّر قراءة الملف', error: true);
        return;
      }
      setState(() => _sending = true);
      await ref.read(repoProvider).sendGroupAttachment(
            bytes: bytes,
            name: f.name,
            kind: choice == 'file' ? attachmentKindFromName(f.name) : choice,
            caption: _input.text.trim(),
          );
      _input.clear();
      Sfx.success();
      _refresh();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      if (_scroll.hasClients) {
        _scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      }
    } catch (e) {
      if (mounted) showSnack(context, 'تعذّر إرسال المرفق: $e', error: true);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final peersAsync = ref.watch(groupPeersProvider);
    final msgsAsync = ref.watch(groupMessagesProvider);
    final st = ref.watch(settingsProvider).valueOrNull ?? const <String, String>{};
    final allowCloudMedia = (st['allow_cloud_media_sync'] ?? '0') == '1';
    final peers = peersAsync.valueOrNull ?? const <GroupPeer>[];
    // أسماء كل الأجهزة (حتى المطرودة): رسائل من غادر تبقى منسوبة لاسمه.
    final allNames =
        ref.watch(allDeviceNamesProvider).valueOrNull ?? const <String, String>{};
    final names = {...allNames, for (final p in peers) p.deviceId: p.name};
    final ourId = peers
        .where((p) => p.isSelf)
        .map((p) => p.deviceId)
        .firstOrNull;

    final peerStrip = peers.isEmpty
        ? const SizedBox.shrink()
        : Container(
            height: 40,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            color: AppColors.surfaceOf(context),
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: peers.length,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (_, i) => _PeerChip(peer: peers[i]),
            ),
          );

    return Scaffold(
      appBar: widget.embedded
          ? null
          : AppBar(
              title: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(context.tr('دردشة المجموعة'), style: const TextStyle(fontSize: 16)),
                  const Text(
                    'للتواصل بين أجهزة المجموعة فقط',
                    style: TextStyle(fontSize: 11, color: Colors.grey),
                  ),
                ],
              ),
              bottom: PreferredSize(
                preferredSize: const Size.fromHeight(40),
                child: peerStrip,
              ),
            ),
      body: Column(
        children: [
          if (widget.embedded && peers.isNotEmpty) peerStrip,
          // ملاحظة دائمة: نطاق الدردشة داخلي فقط.
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            color: AppColors.infoSoftOf(context),
            child: Row(
              children: [
                Icon(Icons.info_outline,
                    size: 16, color: AppColors.infoOf(context)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'هذه الدردشة للتواصل بين أجهزة المجموعة فقط، ومتاحة '
                    'للجميع حتى بدون صلاحيات — تواصل مع المدير وبقية الأجهزة.',
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.5,
                      color: AppColors.infoOf(context),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: msgsAsync.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (e, _) => Center(child: Text('$e')),
              data: (msgs) {
                if (msgs.isEmpty) {
                  return const EmptyState(
                    icon: Icons.groups_outlined,
                    title: 'ابدأ محادثة المجموعة',
                    message:
                        'رسائلك تصل فورياً إلى كل أجهزة المجموعة المتصلة.',
                  );
                }
                return ListView.builder(
                  controller: _scroll,
                  padding: const EdgeInsets.all(14),
                  itemCount: msgs.length,
                  itemBuilder: (context, i) {
                    final m = msgs[i];
                    final mine = m.sender == ourId || m.sender == 'me';
                    // من غادر المجموعة تبقى رسائله باسمه (يُوسم «غادر»).
                    final inGroup = peers.any((p) => p.deviceId == m.sender);
                    final known = names[m.sender];
                    return _GroupBubble(
                      message: m,
                      mine: mine,
                      senderName: mine
                          ? 'أنا'
                          : known == null
                              ? 'جهاز غادر المجموعة'
                              : inGroup
                                  ? known
                                  : '$known (غادر المجموعة)',
                      onOpenRef: widget.onOpenEntity == null
                          ? null
                          : (type, id) async {
                              if (!widget.embedded &&
                                  Navigator.canPop(context)) {
                                Navigator.pop(context);
                              }
                              await widget.onOpenEntity!(type, id);
                            },
                    );
                  },
                );
              },
            ),
          ),
          SafeArea(
            child: Container(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
              color: AppColors.surfaceOf(context),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_pendingRef != null)
                    Container(
                      margin: const EdgeInsets.only(bottom: 6),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.primarySoftOf(context),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: AppColors.primaryOf(context)
                              .withValues(alpha: 0.3),
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.alternate_email_rounded,
                              size: 16, color: AppColors.primaryOf(context)),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  _pendingRef!['ref_title'] ?? '',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w800,
                                  ),
                                ),
                                if ((_pendingRef!['ref_subtitle'] ?? '')
                                    .isNotEmpty)
                                  Text(
                                    _pendingRef!['ref_subtitle']!,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: AppColors.text3Of(context),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.close, size: 16),
                            onPressed: () =>
                                setState(() => _pendingRef = null),
                          ),
                        ],
                      ),
                    ),
                  Row(
                    children: [
                      IconButton(
                        tooltip: context.tr('الإشارة إلى عملية أو حساب أو صنف'),
                        onPressed: _sending ? null : _pickEntityReference,
                        icon: Icon(
                          Icons.alternate_email_rounded,
                          size: 20,
                          color: _pendingRef != null
                              ? AppColors.primaryOf(context)
                              : null,
                        ),
                      ),
                      IconButton(
                        tooltip: allowCloudMedia
                            ? 'إرفاق صورة أو ملف'
                            : 'الوسائط معطّلة من إدارة النظام لتوفير المساحة السحابية',
                        onPressed: _sending ? null : _pickAttachment,
                        icon: Icon(
                          allowCloudMedia
                              ? Icons.attach_file
                              : Icons.attach_file_outlined,
                          size: 20,
                          color: allowCloudMedia
                              ? null
                              : Theme.of(context).disabledColor,
                        ),
                      ),
                      Expanded(
                        child: TextField(
                          controller: _input,
                          decoration: InputDecoration(
                            hintText: context.tr('اكتب رسالة أو أشر لسجل عبر @ ...'),
                            isDense: true,
                          ),
                          onSubmitted: (_) => _send(),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton.filled(
                        tooltip: context.tr('إرسال'),
                        onPressed: _sending ? null : _send,
                        icon: _sending
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.send, size: 20),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// اسم جهاز بخط صغير + شارة حالة ملونة:
/// أخضر = متصل، رمادي = غير متصل، أحمر = موقوف، برتقالي = حساب معلق.
class _PeerChip extends StatelessWidget {
  final GroupPeer peer;
  const _PeerChip({required this.peer});

  @override
  Widget build(BuildContext context) {
    final (color, tip) = peer.suspended
        ? (Colors.red, 'موقوف من المدير')
        : peer.pendingUser
            ? (Colors.orange, 'حسابه معلق — بانتظار تعيين المدير')
            : peer.online
                ? (Colors.green, 'متصل الآن')
                : (Colors.grey, 'غير متصل');
    // ألوان متوافقة مع الثيم: شريط التطبيق فاتح فكان النص الأبيض غير مرئي.
    final onBar = AppColors.textOf(context);
    return Tooltip(
      message: tip,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: AppColors.surface2Of(context),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.borderOf(context)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 9,
              height: 9,
              decoration: BoxDecoration(
                color: color,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 5),
            Text(
              peer.isSelf ? '${peer.name} (أنا)' : peer.name,
              style: TextStyle(
                fontSize: 11,
                color: onBar,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (peer.isOwner) ...[
              const SizedBox(width: 3),
              const Icon(Icons.security, size: 11, color: Colors.amber),
            ],
          ],
        ),
      ),
    );
  }
}

class _GroupBubble extends StatelessWidget {
  final ChatMessage message;
  final bool mine;
  final String senderName;
  final Future<void> Function(String type, String id)? onOpenRef;
  const _GroupBubble({
    required this.message,
    required this.mine,
    required this.senderName,
    this.onOpenRef,
  });

  Map<String, Object?>? _parseRef() {
    if (message.kind != 'text' || message.payload.trim().isEmpty) return null;
    try {
      final dec = jsonDecode(message.payload);
      if (dec is Map &&
          '${dec['ref_type'] ?? ''}'.isNotEmpty &&
          '${dec['ref_id'] ?? ''}'.isNotEmpty) {
        return Map<String, Object?>.from(dec);
      }
    } catch (_) {}
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final entityRef = _parseRef();
    return Align(
      alignment: mine ? Alignment.centerLeft : Alignment.centerRight,
      // (دفعة 58 — متطلب 5) ضغطة مطوّلة تنسخ نص الرسالة للحافظة.
      child: GestureDetector(
        onLongPress: message.body.trim().isEmpty
            ? null
            : () async {
                await Clipboard.setData(ClipboardData(text: message.body));
                if (context.mounted) {
                  showSnack(context, 'تم نسخ نص الرسالة ✅');
                }
              },
        child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * .76,
        ),
        decoration: BoxDecoration(
          color: mine
              ? AppColors.primarySoftOf(context)
              : AppColors.surface2Of(context),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.borderOf(context)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              senderName,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w800,
                color: mine
                    ? AppColors.primaryOf(context)
                    : AppColors.infoOf(context),
              ),
            ),
            const SizedBox(height: 3),
            AttachmentView(message: message),
            if (entityRef != null) ...[
              InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: onOpenRef == null
                    ? null
                    : () => onOpenRef!(
                          '${entityRef['ref_type']}',
                          '${entityRef['ref_id']}',
                        ),
                child: Container(
                  margin: const EdgeInsets.only(bottom: 6),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.surfaceOf(context),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: AppColors.primaryOf(context).withValues(alpha: 0.35),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        switch ('${entityRef['ref_type']}') {
                          'tx' => Icons.receipt_long_outlined,
                          'account' => Icons.person_outline,
                          'item' => Icons.inventory_2_outlined,
                          'voucher' => Icons.description_outlined,
                          _ => Icons.link,
                        },
                        size: 18,
                        color: AppColors.primaryOf(context),
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${entityRef['ref_title'] ?? 'سجل مرتبط'}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w800,
                                color: AppColors.primaryOf(context),
                              ),
                            ),
                            if ('${entityRef['ref_subtitle'] ?? ''}'
                                .isNotEmpty)
                              Text(
                                '${entityRef['ref_subtitle']}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: AppColors.text3Of(context),
                                ),
                              ),
                          ],
                        ),
                      ),
                      if (onOpenRef != null) ...[
                        const SizedBox(width: 6),
                        Icon(
                          Icons.open_in_new_rounded,
                          size: 14,
                          color: AppColors.primaryOf(context),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
            if (message.body.isNotEmpty)
              Text(
                message.body,
                style: const TextStyle(fontSize: 13.5, height: 1.5),
              ),
            const SizedBox(height: 4),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.schedule,
                    size: 10, color: AppColors.text3Of(context)),
                const SizedBox(width: 3),
                Text(
                  Fmt.dateTime(message.createdAt),
                  style: TextStyle(
                    fontSize: 10,
                    color: AppColors.text3Of(context),
                  ),
                ),
              ],
            ),
          ],
        ),
        ),
      ),
    );
  }
}

/// يستنتج نوع المرفق (image/video/audio/file) من امتداد اسم الملف.
/// مشتركة بين دردشة المجموعة والمحادثات الفردية.
String attachmentKindFromName(String name) {
  final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
  if (const {'jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp'}.contains(ext)) {
    return 'image';
  }
  if (const {'mp4', 'mkv', 'avi', 'mov', '3gp', 'webm'}.contains(ext)) {
    return 'video';
  }
  if (const {'m4a', 'mp3', 'aac', 'wav', 'ogg', 'opus'}.contains(ext)) {
    return 'audio';
  }
  return 'file';
}

/// عرض مرفق الرسالة (صورة/فيديو/صوت/ملف) داخل الفقاعة.
/// الصور تُعرض مصغّرة والنقر عليها أو على غيرها يفتحها بتطبيق النظام؛
/// الرسائل الصوتية تعمل بزر تشغيل داخلي مباشر.
class AttachmentView extends StatefulWidget {
  final ChatMessage message;
  const AttachmentView({super.key, required this.message});

  @override
  State<AttachmentView> createState() => AttachmentViewState();
}

class AttachmentViewState extends State<AttachmentView> {
  bool _playing = false;

  Map<String, Object?> get _meta {
    try {
      final d = jsonDecode(widget.message.payload);
      return d is Map ? Map<String, Object?>.from(d) : const {};
    } catch (_) {
      return const {};
    }
  }

  String _sizeLabel(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  Future<void> _open(String path) async {
    final ok = await ChatMedia.openFile(path);
    if (!ok && mounted) {
      showSnack(context, 'تعذّر فتح الملف — ربما حُذف من الجهاز', error: true);
    }
  }

  Future<void> _togglePlay(String path) async {
    if (_playing) {
      await ChatMedia.stopPlayback();
      setState(() => _playing = false);
      return;
    }
    final ok = await ChatMedia.playFile(path);
    if (!ok) {
      if (mounted) showSnack(context, 'تعذّر تشغيل التسجيل', error: true);
      return;
    }
    setState(() => _playing = true);
    // لا حدث انتهاء من القناة — نعيد الزر بعد مهلة معقولة حسب حجم الملف.
    final size = (_meta['size'] as num?)?.toInt() ?? 0;
    final estSeconds = (size / 8000).clamp(2, 300).toInt();
    Future.delayed(Duration(seconds: estSeconds), () {
      if (mounted) setState(() => _playing = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final kind = widget.message.kind;
    if (kind == 'text' || kind == 'statement' || kind == 'voucher') {
      return const SizedBox.shrink();
    }
    final meta = _meta;
    // المسار المخزن نسبي (chat_media/...) أو مطلق قديم — نحوّله للمطلق هنا.
    final path = MediaPaths.toAbsolute((meta['path'] ?? '') as String);
    final name = (meta['name'] ?? 'ملف') as String;
    final size = (meta['size'] as num?)?.toInt() ?? 0;
    final exists = path.isNotEmpty && File(path).existsSync();

    // صورة: معاينة مصغّرة قابلة للنقر.
    if (kind == 'image' && exists) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: GestureDetector(
          onTap: () => _open(path),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Image.file(
              File(path),
              width: 200,
              height: 200,
              fit: BoxFit.cover,
              // (PR-8) حدة Retina لصورة المحادثة.
              cacheWidth: crispCacheWidth(context, 200),
              filterQuality: FilterQuality.medium,
              errorBuilder: (_, __, ___) => const SizedBox.shrink(),
            ),
          ),
        ),
      );
    }

    // صوت: زر تشغيل/إيقاف داخلي.
    if (kind == 'audio') {
      return Padding(
        padding: const EdgeInsets.only(bottom: 4),
        child: InkWell(
          onTap: exists ? () => _togglePlay(path) : null,
          borderRadius: BorderRadius.circular(10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                _playing ? Icons.stop_circle : Icons.play_circle_fill,
                size: 34,
                color: exists
                    ? AppColors.primaryOf(context)
                    : AppColors.text3Of(context),
              ),
              const SizedBox(width: 8),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(context.tr('رسالة صوتية 🎙️'),
                      style: const TextStyle(
                          fontSize: 12.5, fontWeight: FontWeight.w700)),
                  Text(
                    exists ? _sizeLabel(size) : 'الملف غير متاح',
                    style: TextStyle(
                        fontSize: 10.5, color: AppColors.text3Of(context)),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    // فيديو أو ملف عام: بطاقة باسم الملف تفتح بتطبيق النظام.
    final (icon, label) = kind == 'video'
        ? (Icons.videocam, 'فيديو')
        : (Icons.insert_drive_file_outlined, 'ملف');
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: InkWell(
        onTap: exists ? () => _open(path) : null,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: AppColors.surfaceOf(context),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppColors.borderOf(context)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 28, color: AppColors.infoOf(context)),
              const SizedBox(width: 8),
              Flexible(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontSize: 12.5, fontWeight: FontWeight.w700),
                    ),
                    Text(
                      exists ? '$label · ${_sizeLabel(size)}' : 'الملف غير متاح',
                      style: TextStyle(
                          fontSize: 10.5, color: AppColors.text3Of(context)),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
