import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/device_names.dart';
import '../core/format.dart';
import '../core/l10n.dart';
import '../core/sfx.dart';
import '../core/models.dart';
import '../core/theme.dart';
import '../data/providers.dart';
import 'widgets.dart';

class DeviceCard extends StatelessWidget {
  final Map<String, Object?> data;
  final List<AppUser> users;
  final Future<void> Function(int? userId) onAssign;
  final VoidCallback onRename;
  final VoidCallback onRevoke;
  final VoidCallback onRestore;
  final VoidCallback onExpel;
  final VoidCallback? onPermissions;
  final VoidCallback? onCloudLink;

  final VoidCallback? onPurge;

  final Future<void> Function(UserRole role)? onRoleChanged;
  final bool isSelf;
  final bool isOwnerDevice;

  final bool canManageMembers;
  const DeviceCard({
    super.key,
    required this.data,
    required this.users,
    required this.onAssign,
    required this.onRename,
    required this.onRevoke,
    required this.onRestore,
    required this.onExpel,
    this.onPermissions,
    this.onCloudLink,
    this.onPurge,
    this.onRoleChanged,
    required this.isSelf,
    required this.isOwnerDevice,
    required this.canManageMembers,
  });

  @override
  Widget build(BuildContext context) {
    final isOwnerRow = ((data['is_owner'] as int?) ?? 0) == 1 || isOwnerDevice;
    final name = resolveMemberUnifiedName(
      deviceName: data['name'] as String?,
      userName: data['user_name'] as String?,
      isOwner: isOwnerRow,
    );
    final platform = (data['platform'] ?? '') as String;
    final expelled = ((data['expelled_at'] ?? '') as String).isNotEmpty;
    final revoked =
        ((data['revoked_at'] ?? '') as String).isNotEmpty && !expelled;
    final inactive = expelled || revoked;
    final lastSeen = (data['last_seen_at'] ?? '') as String;
    final userRole = data['user_role'] as String?;

    final lastSeenDt = DateTime.tryParse(lastSeen);
    final staleForMonth = lastSeenDt != null &&
        DateTime.now().difference(lastSeenDt) > const Duration(days: 30);
    final cloudOnline = lastSeenDt != null &&
        DateTime.now().difference(lastSeenDt) < const Duration(minutes: 5);
    final role = isOwnerRow
        ? UserRole.admin
        : (userRole == null || userRole.isEmpty
            ? null
            : UserRole.fromCode(userRole));

    final (statusColor, statusLabel) = expelled
        ? (Colors.red, context.tr('مطرود'))
        : revoked
            ? (Colors.deepOrange, context.tr('محظور'))
            : staleForMonth
                ? (Colors.redAccent, context.tr('خامل'))
                : (cloudOnline || isSelf)
                    ? (const Color(0xFF10B981), context.tr('متصل'))
                    : (Colors.blueGrey, context.tr('غير متصل'));

    final parsedLastSeen =
        lastSeen.isEmpty ? null : safeParseNullableDateTime(lastSeen);
    final lastSeenLabel = lastSeen.isEmpty
        ? ''
        : (parsedLastSeen == null
            ? lastSeen
            : Fmt.relative(parsedLastSeen, isEn: context.l10n.isEn));
    final rawLastSync = '${data['last_sync_at'] ?? ''}'.trim();
    final parsedLastSync =
        rawLastSync.isEmpty ? null : safeParseNullableDateTime(rawLastSync);
    final lastSyncLabel = rawLastSync.isEmpty
        ? ''
        : (parsedLastSync == null
            ? rawLastSync
            : Fmt.relative(parsedLastSync, isEn: context.l10n.isEn));

    final canTapRole =
        !inactive && !isSelf && !isOwnerRow && canManageMembers && onPermissions != null;

    final metadataItems = <Widget>[
      if (lastSeenLabel.isNotEmpty)
        _smallLabel(context, context.tr('آخر ظهور'), lastSeenLabel),
      if (lastSyncLabel.isNotEmpty)
        _smallLabel(context, context.tr('آخر مزامنة'), lastSyncLabel),
      if (lastSeenLabel.isEmpty && lastSyncLabel.isEmpty)
        _smallLabel(context, context.tr('الحالة'), statusLabel),
    ];

    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Container(
        decoration: BoxDecoration(
          color: isDark ? AppColors.dSurface : Colors.white,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: Theme.of(context).dividerColor.withValues(alpha: 0.45),
          ),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // السطر 1: نقطة الحالة + الاسم + شارة الدور القابلة للنقر + قائمة الإجراءات
            Row(
              children: [
                Tooltip(
                  message: statusLabel,
                  child: Container(
                    width: 9,
                    height: 9,
                    decoration: BoxDecoration(
                      color: statusColor,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 13.5,
                    ),
                  ),
                ),
                if (role != null) ...[
                  const SizedBox(width: 6),
                  InkWell(
                    key: ValueKey('device_role_badge_${data['id'] ?? name}'),
                    borderRadius: BorderRadius.circular(20),
                    onTap: canTapRole ? onPermissions : null,
                    child: _RoleBadge(role: role),
                  ),
                ],
                const SizedBox(width: 2),
                _buildActionsMenu(
                  context,
                  expelled: expelled,
                  revoked: revoked,
                  inactive: inactive,
                  name: name,
                  platform: platform,
                  statusLabel: statusLabel,
                  lastSeenLabel: lastSeenLabel,
                  lastSyncLabel: lastSyncLabel,
                  roleLabel: role == null ? '—' : context.tr(role.label),
                ),
              ],
            ),
            // السطر 2: آخر ظهور + آخر مزامنة بشكل مضغوط
            const SizedBox(height: 3),
            Padding(
              padding: const EdgeInsetsDirectional.only(start: 17),
              child: Wrap(
                spacing: 6,
                runSpacing: 2,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (var i = 0; i < metadataItems.length; i++) ...[
                    if (i > 0)
                      Text(
                        '•',
                        style: TextStyle(
                          fontSize: 10.5,
                          color: AppColors.text3Of(context),
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    metadataItems[i],
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildActionsMenu(
    BuildContext context, {
    required bool expelled,
    required bool revoked,
    required bool inactive,
    required String name,
    required String platform,
    required String statusLabel,
    required String lastSeenLabel,
    required String lastSyncLabel,
    required String roleLabel,
  }) {
    final items = <PopupMenuEntry<String>>[];

    void add(String value, IconData icon, Color color, String label,
        {bool enabled = true}) {
      items.add(PopupMenuItem<String>(
        value: value,
        enabled: enabled,
        child: Row(
          children: [
            Icon(icon, size: 18, color: enabled ? color : Colors.grey),
            const SizedBox(width: 10),
            Expanded(
              child: Text(label, style: const TextStyle(fontSize: 13)),
            ),
          ],
        ),
      ));
    }

    final isOwnerRow = ((data['is_owner'] as int?) ?? 0) == 1 || isOwnerDevice;
    if (!expelled &&
        !isSelf &&
        !isOwnerRow &&
        canManageMembers &&
        onPermissions != null) {
      add('perms', Icons.verified_user_outlined, Colors.teal,
          context.tr('إدارة صلاحيات الجهاز'),
          enabled: !inactive);
    }
    if (canManageMembers || isSelf) {
      add('rename', Icons.edit_outlined, Colors.blueGrey,
          context.tr('تعديل اسم العضو'),
          enabled: !inactive);
    }
    add('details', Icons.info_outline_rounded, const Color(0xFF0284C7),
        context.tr('تفاصيل الجهاز'));
    if (!expelled && !isOwnerRow) {
      if (revoked) {
        add('restore', Icons.verified_user_outlined, Colors.green,
            context.tr('إعادة السماح (إلغاء الحظر)'),
            enabled: !isSelf);
      } else {
        add('revoke', Icons.block, Colors.orange, context.tr('حظر الجهاز'),
            enabled: !isSelf);
      }
    }
    if (!expelled &&
        !isSelf &&
        !isOwnerRow &&
        canManageMembers &&
        onCloudLink != null &&
        revoked) {
      add('cloudlink', Icons.cloud_sync_outlined, const Color(0xFF0EA5E9),
          context.tr('ربط العضو عبر السحابة'));
    }
    if (!expelled && !isSelf && !isOwnerRow) {
      add('expel', Icons.person_remove, Colors.red,
          context.tr('إزالة من المجموعة'));
    }
    if (!isSelf && !isOwnerRow && canManageMembers && onPurge != null) {
      if (items.isNotEmpty) items.add(const PopupMenuDivider());
      add('purge', Icons.delete_forever, Colors.red.shade700,
          context.tr('حذف نهائي من السجل'));
    }

    if (items.isEmpty) return const SizedBox.shrink();

    return PopupMenuButton<String>(
      tooltip: context.tr('إجراءات الجهاز'),
      icon: const Icon(Icons.more_vert, size: 20),
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
      itemBuilder: (_) => items,
      onSelected: (v) {
        switch (v) {
          case 'details':
            _showDetailsDialog(
              context,
              name: name,
              platform: platform,
              statusLabel: statusLabel,
              lastSeenLabel: lastSeenLabel,
              lastSyncLabel: lastSyncLabel,
              roleLabel: roleLabel,
            );
          case 'perms':
            onPermissions?.call();
          case 'rename':
            onRename();
          case 'restore':
            onRestore();
          case 'revoke':
            onRevoke();
          case 'cloudlink':
            onCloudLink?.call();
          case 'expel':
            onExpel();
          case 'purge':
            onPurge?.call();
        }
      },
    );
  }

  Future<void> _showDetailsDialog(
    BuildContext context, {
    required String name,
    required String platform,
    required String statusLabel,
    required String lastSeenLabel,
    required String lastSyncLabel,
    required String roleLabel,
  }) {
    final fullId = '${data['id'] ?? '—'}';
    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            Icon(_iconFor(platform), size: 20),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                name,
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _detailRow(ctx, 'الحالة', statusLabel),
            _detailRow(ctx, 'الدور', roleLabel),
            if (platform.isNotEmpty) _detailRow(ctx, 'المنصة', platform),
            if (lastSeenLabel.isNotEmpty) _detailRow(ctx, 'آخر ظهور', lastSeenLabel),
            if (lastSyncLabel.isNotEmpty) _detailRow(ctx, 'آخر مزامنة', lastSyncLabel),
            const SizedBox(height: 8),
            const Divider(height: 1),
            const SizedBox(height: 8),
            Text(
              'بصمة الجهاز:',
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: AppColors.text2Of(ctx),
              ),
            ),
            const SizedBox(height: 4),
            SelectableText(
              fullId,
              textDirection: TextDirection.ltr,
              style: const TextStyle(fontSize: 11.5, fontFamily: 'monospace'),
            ),
          ],
        ),
        actions: [
          TextButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: fullId));
              if (ctx.mounted) {
                showSnack(ctx, 'تم نسخ بصمة الجهاز');
              }
            },
            icon: const Icon(Icons.copy_rounded, size: 16),
            label: Text(ctx.tr('نسخ البصمة')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(ctx.tr('إغلاق')),
          ),
        ],
      ),
    );
  }

  Widget _detailRow(BuildContext context, String label, String value) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          children: [
            Text(
              '$label: ',
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: AppColors.text2Of(context),
              ),
            ),
            Expanded(
              child: Text(
                value,
                style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      );

  IconData _iconFor(String p) => switch (p) {
        'android' => Icons.phone_android,
        'ios' => Icons.phone_iphone,
        'windows' => Icons.laptop_windows,
        'linux' || 'macos' => Icons.computer,
        _ => Icons.devices,
      };

  Widget _smallLabel(BuildContext context, String k, String v) => RichText(
        text: TextSpan(
          style: TextStyle(
            fontSize: 11,
            color: AppColors.text2Of(context),
            height: 1.4,
          ),
          children: [
            TextSpan(
              text: '$k: ',
              style: const TextStyle(fontWeight: FontWeight.w700),
            ),
            TextSpan(text: v),
          ],
        ),
      );
}

class _RoleBadge extends StatelessWidget {
  final UserRole role;
  const _RoleBadge({required this.role});

  @override
  Widget build(BuildContext context) {
    final (bg, fg) = switch (role) {
      UserRole.admin => (const Color(0xFFF59E0B), Colors.white),
      UserRole.agent => (const Color(0xFF7C3AED), Colors.white),
      UserRole.accountant => (const Color(0xFF10B981), Colors.white),
      UserRole.cashier => (const Color(0xFFF97316), Colors.white),
      UserRole.dataentry => (const Color(0xFFA855F7), Colors.white),
      UserRole.viewer => (const Color(0xFF6B7280), Colors.white),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
            color: bg.withValues(alpha: .35),
            blurRadius: 4,
            offset: const Offset(0, 1),
          ),
        ],
      ),
      child: Text(
        '${role.icon} ${context.tr(role.label)}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 10,
          color: fg,
          fontWeight: FontWeight.w800,
        ),
      ),
    );
  }
}

Future<void> showDevicePermissionsDialog(
  BuildContext context,
  WidgetRef ref,
  Map<String, Object?> device,
) async {
  final repo = ref.read(repoProvider);
  final devId = '${device['id'] ?? ''}'.trim();
  final coOwners = await repo.coOwnerDeviceIds();
  if (!context.mounted) return;
  if (((device['is_owner'] as int?) ?? 0) == 1 ||
      devId == repo.deviceId ||
      coOwners.contains(devId)) {
    showSnack(
      context,
      context.tr('لا يمكن خفض رتبة جهاز المالك أو وضعه كوكيل.'),
      error: true,
    );
    return;
  }
  final users = ref.read(usersProvider).valueOrNull ?? const <AppUser>[];
  final uid = device['user_id'] as int?;
  AppUser? current;
  if (uid != null) {
    try {
      current = users.firstWhere((u) => u.id == uid);
    } catch (_) {
      current = null;
    }
  }
  final rawRoleCode = (device['user_role'] as String?) ?? '';
  var role = current?.role ??
      (rawRoleCode.isNotEmpty && rawRoleCode != UserRole.admin.code
          ? UserRole.fromCode(rawRoleCode)
          : UserRole.cashier);
  if (role == UserRole.admin) {
    role = UserRole.agent;
  }
  var perms = <String>{
    if (current != null)
      ...kPerms
          .where((p) => (current!.permissions[p.key] ?? false))
          .map((p) => p.key)
    else
      ...defaultPerms(role).entries.where((e) => e.value).map((e) => e.key),
  };
  final engine = ref.read(syncEngineProvider);

  await showDialog<void>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setDlg) {
        void setRole(UserRole r) {
          setDlg(() {
            role = r;
            perms = defaultPerms(r)
                .entries
                .where((e) => e.value)
                .map((e) => e.key)
                .toSet();
          });
        }

        final isAgent = role == UserRole.agent;
        return AlertDialog(
          title: Text(
            '${ctx.tr('تعيين صلاحيات')}: ${device['name'] ?? ctx.tr('الجهاز')}',
          ),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    ctx.tr('الدور الوظيفي'),
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (final r in UserRole.values)
                        if (r != UserRole.admin)
                          ChoiceChip(
                            label: Text('${r.icon} ${ctx.tr(r.label)}'),
                            selected: role == r,
                            onSelected: (_) => setRole(r),
                          ),
                    ],
                  ),
                  if (isAgent)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        ctx.tr(
                          '🛡️ الوكيل يملك الصلاحيات التشغيلية والتقارير أثناء غياب المدير، بدون إدارة الأجهزة أو الدعوات (محصورة بالمالك).',
                        ),
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.5,
                          color: AppColors.infoOf(ctx),
                        ),
                      ),
                    ),
                  const SizedBox(height: 14),
                  Text(
                    ctx.tr('الصلاحيات التفصيلية'),
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 4),
                  for (final p in kPerms)
                    if (p.key != 'manage_users')
                      CheckboxListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        value: perms.contains(p.key),
                        title: Text(ctx.tr(p.label)),
                        onChanged: (v) => setDlg(() {
                          if (v == true) {
                            perms.add(p.key);
                          } else {
                            perms.remove(p.key);
                          }
                        }),
                      ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(ctx.tr('إلغاء')),
            ),
            FilledButton(
              onPressed: () async {
                try {
                  await repo.setDevicePermissions(
                      device['id'] as String, role, perms);
                  await engine.broadcastRosterChange();
                  bump(ref);
                  if (ctx.mounted) Navigator.pop(ctx);
                  Sfx.success();
                } catch (e) {
                  Sfx.error();
                  if (ctx.mounted) {
                    showSnack(
                      ctx,
                      '${ctx.tr('تعذّر حفظ الصلاحيات')}: $e',
                      error: true,
                    );
                  }
                }
              },
              child: Text(ctx.tr('حفظ الصلاحيات')),
            ),
          ],
        );
      },
    ),
  );
}

