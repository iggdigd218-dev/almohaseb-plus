import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/accounting.dart';
import '../core/business_activity.dart';
import '../core/desktop.dart';
import '../core/format.dart';
import '../core/l10n.dart';
import '../core/models.dart';
import '../core/sfx.dart';
import '../core/theme.dart';
import '../core/workspace_mode.dart';
import '../data/providers.dart';
import 'desktop_widgets.dart';
import 'home_shell.dart' show AppScreen, DrawerItems;
import 'reports_screen.dart' show ReportTab, reportTabProvider;
import 'widgets.dart';
import 'widgets/quick_start_card.dart';
import 'widgets/restaurant_shift_close_sheet.dart';

/// لوحة التحكم الرئيسية — تصميم مبسّط وقابل للتخصيص المرن (ملاحظة #7):
///  - بطاقة ملخّص الحساب أعلى الشاشة مع سحب أفقي بين العملات.
///  - شبكة بطاقات بدون تكرار الشريط السفلي (المبيعات، المشتريات، الموردون، المنتجات، الديون، التذكيرات).
///  - زر `+` لإضافة بطاقات إضافية من الكتالوج، ضغط مطوّل للتخصيص/الحذف، وسحب وإفلات لإعادة الترتيب.
///  - التنبيهات وآخر العمليات.
class DashboardScreen extends ConsumerStatefulWidget {
  final void Function(AppScreen)? onOpen;
  const DashboardScreen({super.key, this.onOpen});

  @override
  ConsumerState<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends ConsumerState<DashboardScreen> {
  static const List<String> _defaultTileIds = <String>[
    'pos',
    'purchases',
    'suppliers',
    'inventory',
    'vouchers',
    'reminders',
  ];

  static const List<_Tile> _catalog = <_Tile>[
    _Tile(
      id: 'pos',
      label: 'المبيعات',
      subtitle: 'نقطة البيع السريعة',
      icon: Icons.shopping_cart_rounded,
      g1: Color(0xFF22C55E),
      g2: Color(0xFF16A34A),
      target: AppScreen.pos,
    ),
    _Tile(
      id: 'purchases',
      label: 'المشتريات',
      subtitle: 'بضاعة الجملة والفواتير',
      icon: Icons.local_shipping_rounded,
      g1: Color(0xFF14B8A6),
      g2: Color(0xFF0D9488),
      target: AppScreen.purchases,
    ),
    _Tile(
      id: 'suppliers',
      label: 'الموردون',
      subtitle: 'حسابات التجار والموردين',
      icon: Icons.store_mall_directory_rounded,
      g1: Color(0xFFFB923C),
      g2: Color(0xFFEA580C),
      target: AppScreen.suppliers,
    ),
    _Tile(
      id: 'inventory',
      label: 'إدارة المنتجات',
      subtitle: 'الأصناف والمخزون والصلاحية',
      icon: Icons.inventory_2_rounded,
      g1: Color(0xFFA78BFA),
      g2: Color(0xFF8B5CF6),
      target: AppScreen.inventory,
    ),
    _Tile(
      id: 'vouchers',
      label: 'السندات والديون',
      subtitle: 'سندات القبض والصرف',
      icon: Icons.credit_card_rounded,
      g1: Color(0xFFFBBF24),
      g2: Color(0xFFF59E0B),
      target: AppScreen.vouchers,
    ),
    _Tile(
      id: 'reminders',
      label: 'التنبيهات والتذكيرات',
      subtitle: 'مواعيد السداد والمتابعة',
      icon: Icons.notifications_active_rounded,
      g1: Color(0xFFF59E0B),
      g2: Color(0xFFD97706),
      target: AppScreen.reminders,
    ),
    _Tile(
      id: 'transactions',
      label: 'المعاملات والمصروفات',
      subtitle: 'سجل القيود والمصروفات',
      icon: Icons.description_rounded,
      g1: Color(0xFF38BDF8),
      g2: Color(0xFF0EA5E9),
      target: AppScreen.transactions,
    ),
    _Tile(
      id: 'accounts',
      label: 'العملاء',
      subtitle: 'دفتر حسابات العملاء',
      icon: Icons.groups_rounded,
      g1: Color(0xFF3B82F6),
      g2: Color(0xFF2563EB),
      target: AppScreen.accounts,
    ),
    _Tile(
      id: 'reports',
      label: 'التقارير',
      subtitle: 'الإحصائيات والتقارير المالية',
      icon: Icons.bar_chart_rounded,
      g1: Color(0xFF818CF8),
      g2: Color(0xFF6366F1),
      target: AppScreen.reports,
    ),
    _Tile(
      id: 'currencies',
      label: 'العملات',
      subtitle: 'أسعار الصرف والعملات',
      icon: Icons.currency_exchange_rounded,
      g1: Color(0xFF0EA5E9),
      g2: Color(0xFF0284C7),
      target: AppScreen.currencies,
    ),
    _Tile(
      id: 'cashboxes',
      label: 'الصناديق والمصروفات',
      subtitle: 'الخزائن والمصروفات التشغيلية',
      icon: Icons.account_balance_wallet_rounded,
      g1: Color(0xFF10B981),
      g2: Color(0xFF059669),
      target: AppScreen.cashboxes,
    ),
    _Tile(
      id: 'warehouses',
      label: 'المخازن والتحويلات',
      subtitle: 'المستودعات وأرصدة الأصناف',
      icon: Icons.warehouse_rounded,
      g1: Color(0xFF0EA5E9),
      g2: Color(0xFF0284C7),
      target: AppScreen.warehouses,
    ),
    _Tile(
      id: 'employees',
      label: 'الموظفون والرواتب',
      subtitle: 'الرواتب والسلف والحوافز',
      icon: Icons.badge_rounded,
      g1: Color(0xFFA78BFA),
      g2: Color(0xFF7C3AED),
      target: AppScreen.employees,
    ),
    _Tile(
      id: 'backup',
      label: 'النسخ الاحتياطي',
      subtitle: 'النسخ المحلي وGoogle Drive',
      icon: Icons.backup_rounded,
      g1: Color(0xFF14B8A6),
      g2: Color(0xFF0F766E),
      target: AppScreen.backup,
    ),
    _Tile(
      id: 'chat',
      label: 'الدردشة',
      subtitle: 'تواصل فريق العمل',
      icon: Icons.forum_rounded,
      g1: Color(0xFF4ADE80),
      g2: Color(0xFF22C55E),
      target: AppScreen.chat,
    ),
    _Tile(
      id: 'activity',
      label: 'سجل النشاط',
      subtitle: 'مراجعة العمليات والتعديلات',
      icon: Icons.history_rounded,
      g1: Color(0xFF94A3B8),
      g2: Color(0xFF64748B),
      target: AppScreen.activity,
    ),
    _Tile(
      id: 'settings',
      label: 'الإعدادات',
      subtitle: 'إعدادات المنشأة والنظام',
      icon: Icons.settings_rounded,
      g1: Color(0xFF64748B),
      g2: Color(0xFF475569),
      target: AppScreen.settings,
    ),
  ];

  bool _editMode = false;
  int _desktopCurrencyIdx = 0;
  List<String>? _localOverrideIds;
  final ScrollController _cardsScrollCtrl = ScrollController();

  @override
  void dispose() {
    _cardsScrollCtrl.dispose();
    super.dispose();
  }

  bool _isScreenAllowed(AppScreen s) {
    final user = ref.read(currentUserProvider).valueOrNull;
    final devRole = ref.read(deviceRoleProvider).valueOrNull?.role;
    final wsMode = ref.read(workspaceModeProvider).valueOrNull ?? 'standalone';
    final isOwnerAsync = ref.read(isOwnerProvider).valueOrNull;
    final isOwner = (wsMode == 'member') ? false : (isOwnerAsync ?? true);
    final googleLinked = ref.read(googleLinkedProvider).valueOrNull ?? false;
    final st = ref.read(settingsProvider).valueOrNull ?? const <String, String>{};
    final isRestaurant = isRestaurantBusinessActivity(st['businessActivity']);
    final accountingMode = ref.read(restaurantAccountingModeProvider);
    if (isRestaurant &&
        !accountingMode &&
        DrawerItems.isHiddenInSimpleRestaurant(s)) {
      return false;
    }
    final isLocalStandalone = isPureLocalStandaloneState(
      workspaceMode: wsMode,
      settings: st,
      googleLinked: googleLinked,
    );

    final isDeputy = !isOwner &&
        (user?.role == UserRole.agent || devRole == UserRole.agent);
    final isAdmin = isDeputy ||
        ((wsMode == 'member')
            ? false
            : (isOwner ||
                (user?.role == UserRole.admin &&
                    user?.role != UserRole.cashier &&
                    user?.role != UserRole.viewer)));
    final isAccountant = user?.role == UserRole.accountant;
    bool can(String p) => isAdmin || (user == null) || user.can(p);

    return switch (s) {
      AppScreen.pos => can('add_tx'),
      AppScreen.purchases => isAdmin || isAccountant || can('edit_tx'),
      AppScreen.suppliers => isAdmin || isAccountant || can('edit_tx'),
      AppScreen.inventory => can('edit_tx'),
      AppScreen.vouchers => isAdmin || isAccountant || can('approve_vouchers'),
      AppScreen.reminders => isAdmin || isAccountant || can('add_tx'),
      AppScreen.transactions => isAdmin || isAccountant || can('edit_tx'),
      AppScreen.accounts => isAdmin || isAccountant || can('edit_tx'),
      AppScreen.reports => can('view_reports'),
      AppScreen.currencies => can('manage_currencies'),
      AppScreen.cashboxes => isAdmin || isAccountant,
      AppScreen.warehouses => isOwner || (user?.can('manage_warehouses') ?? false),
      AppScreen.employees => isAdmin || isAccountant,
      AppScreen.backup => () {
          if (wsMode == 'member') return false;
          if (user != null &&
              (user.role == UserRole.cashier ||
                  user.role == UserRole.dataentry ||
                  user.role == UserRole.viewer ||
                  user.role == UserRole.accountant)) {
            return false;
          }
          return true;
        }(),
      AppScreen.chat => !isLocalStandalone,
      AppScreen.activity => !isLocalStandalone && isAdmin,
      AppScreen.settings => true,
      _ => false,
    };
  }

  String _layoutKey() {
    final user = ref.read(currentUserProvider).valueOrNull;
    return 'dashboard.layout.${user?.id ?? 0}';
  }

  List<_Tile> _allowedCatalog() =>
      _catalog.where((t) => _isScreenAllowed(t.target)).toList();

  List<_Tile> _resolveActiveTiles(Map<String, String> settings) {
    final allowed = _allowedCatalog();
    final byId = {for (final t in allowed) t.id: t};

    List<String> ids;
    if (_localOverrideIds != null) {
      ids = _localOverrideIds!;
    } else {
      final raw = (settings[_layoutKey()] ?? '').trim();
      List<String>? parsed;
      if (raw.isNotEmpty) {
        try {
          final dec = jsonDecode(raw);
          if (dec is List) {
            parsed = dec.map((e) => '$e').toList();
          }
        } catch (_) {}
      }
      ids = (parsed != null && parsed.isNotEmpty) ? parsed : _defaultTileIds;
    }

    final result = <_Tile>[];
    final seen = <String>{};
    for (final id in ids) {
      final t = byId[id];
      if (t != null && seen.add(id)) {
        result.add(t);
      }
    }
    // إذا كانت كل البطاقات المخصصة محجوبة عن هذا الدور، نسقط للبطاقات الافتراضية المسموحة.
    if (result.isEmpty && _localOverrideIds == null) {
      for (final id in _defaultTileIds) {
        final t = byId[id];
        if (t != null && seen.add(id)) {
          result.add(t);
        }
      }
    }
    return result;
  }

  Future<void> _persistLayout(List<String> ids) async {
    setState(() => _localOverrideIds = List<String>.from(ids));
    try {
      await ref.read(repoProvider).setSetting(_layoutKey(), jsonEncode(ids));
      ref.invalidate(settingsProvider);
    } catch (_) {}
  }

  Future<void> _resetToDefaults() async {
    Sfx.tap();
    final allowedIds = _allowedCatalog().map((t) => t.id).toSet();
    final defaults = _defaultTileIds.where(allowedIds.contains).toList();
    await _persistLayout(defaults);
    if (mounted) {
      setState(() => _editMode = false);
      showSnack(context, context.tr('تمت استعادة الترتيب الافتراضي للبطاقات', 'Default card layout restored'));
    }
  }

  Future<void> _openAddTileSheet(List<_Tile> activeTiles) async {
    Sfx.tap();
    final activeIds = activeTiles.map((t) => t.id).toSet();
    final available =
        _allowedCatalog().where((t) => !activeIds.contains(t.id)).toList();

    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                ctx.tr('إضافة بطاقة إلى الشاشة الرئيسية', 'Add card to home screen'),
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 4),
              Text(
                ctx.tr('اضغط مطولاً على أي بطاقة لتخصيص الترتيب أو الحذف', 'Long-press any card to reorder or remove'),
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(ctx).hintColor,
                ),
              ),
              const Divider(height: 18),
              if (available.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: Column(
                    children: [
                      Text(
                        ctx.tr('تمت إضافة جميع البطاقات المتاحة لصلاحياتك.', 'All cards available for your permissions have been added.'),
                        textAlign: TextAlign.center,
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 10),
                      OutlinedButton.icon(
                        onPressed: () {
                          Navigator.pop(ctx);
                          _resetToDefaults();
                        },
                        icon: const Icon(Icons.restore_rounded, size: 18),
                        label: Text(ctx.tr('استعادة الترتيب الافتراضي', 'Restore default layout')),
                      ),
                    ],
                  ),
                )
              else
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: available.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, i) {
                      final tile = available[i];
                      final isRestaurant =
                          ref.read(isRestaurantActivityProvider);
                      final sub = tile.id == 'inventory' && isRestaurant
                          ? 'الأصناف والأقسام والأسعار'
                          : tile.subtitle;
                      return ListTile(
                        leading: Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              colors: [tile.g1, tile.g2],
                            ),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Icon(tile.icon, color: Colors.white, size: 21),
                        ),
                        title: Text(
                          context.tr(tile.label),
                          style: const TextStyle(fontWeight: FontWeight.w800),
                        ),
                        subtitle: Text(
                          ctx.tr(sub),
                          style: const TextStyle(fontSize: 12),
                        ),
                        trailing: const Icon(Icons.add_circle_outline_rounded),
                        onTap: () {
                          Navigator.pop(ctx);
                          final next = [...activeTiles.map((t) => t.id), tile.id];
                          _persistLayout(next);
                        },
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildQuickCardsSection(
    BuildContext context, {
    required List<_Tile> activeTiles,
    required int pendingReminders,
    bool compact = false,
    bool showAddTile = true,
  }) {
    final totalItems = activeTiles.length + (showAddTile ? 1 : 0);
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxW = constraints.maxWidth.isFinite && constraints.maxWidth > 0
            ? constraints.maxWidth
            : 340.0;
        final visibleCols = maxW >= 700 ? 4 : 3;
        final firstPageCap = visibleCols * 2;
        final needsScroll = totalItems > firstPageCap;
        const spacing = 12.0;
        final peek = needsScroll ? 18.0 : 0.0;
        final tileW =
            ((maxW - spacing * (visibleCols - 1) - peek) / visibleCols)
                .clamp(86.0, 152.0);
        final tileH =
            (tileW / (compact ? 1.08 : 0.88)).clamp(compact ? 104.0 : 112.0, 138.0);
        final rowCount = totalItems <= visibleCols ? 1 : 2;
        final colCount = needsScroll
            ? visibleCols + ((totalItems - firstPageCap + 1) ~/ 2)
            : (totalItems <= visibleCols ? totalItems : visibleCols);

        Widget slotWidget(int slotIndex) {
          if (slotIndex >= totalItems) {
            return SizedBox(width: tileW, height: tileH);
          }
          if (showAddTile && slotIndex == activeTiles.length) {
            return SizedBox(
              width: tileW,
              height: tileH,
              child: _AddCardTile(
                compact: compact,
                onTap: () => _openAddTileSheet(activeTiles),
              ),
            );
          }
          final t = activeTiles[slotIndex];
          final badgeCount = t.id == 'reminders' ? pendingReminders : 0;
          final card = _FeatureTile(
            tile: t,
            big: !compact,
            badgeCount: badgeCount,
            editMode: _editMode,
            onTap: () {
              if (_editMode) return;
              widget.onOpen?.call(t.target);
            },
            onLongPress: () {
              Sfx.tap();
              setState(() => _editMode = true);
            },
            onRemove: _editMode
                ? () {
                    Sfx.tap();
                    final next = activeTiles
                        .where((x) => x.id != t.id)
                        .map((x) => x.id)
                        .toList();
                    _persistLayout(next);
                  }
                : null,
          );

          final Widget interactiveCard;
          if (!_editMode) {
            interactiveCard = card;
          } else {
            interactiveCard = DragTarget<String>(
              onWillAcceptWithDetails: (d) => d.data != t.id,
              onAcceptWithDetails: (d) {
                final ids = activeTiles.map((x) => x.id).toList();
                final fromIdx = ids.indexOf(d.data);
                final toIdx = ids.indexOf(t.id);
                if (fromIdx < 0 || toIdx < 0 || fromIdx == toIdx) return;
                final moved = ids.removeAt(fromIdx);
                ids.insert(toIdx, moved);
                Sfx.tap();
                _persistLayout(ids);
              },
              builder: (ctx, candidates, _) {
                final hovered = candidates.isNotEmpty;
                return AnimatedContainer(
                  duration: const Duration(milliseconds: 140),
                  decoration: hovered
                      ? BoxDecoration(
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(
                            color: AppColors.primaryOf(ctx),
                            width: 2,
                          ),
                        )
                      : null,
                  child: Draggable<String>(
                    data: t.id,
                    feedback: SizedBox(
                      width: tileW,
                      height: tileH,
                      child: Material(
                        color: Colors.transparent,
                        elevation: 8,
                        borderRadius: BorderRadius.circular(18),
                        child: Opacity(opacity: 0.9, child: card),
                      ),
                    ),
                    childWhenDragging: Opacity(
                      opacity: 0.3,
                      child: card,
                    ),
                    child: card,
                  ),
                );
              },
            );
          }

          return SizedBox(
            width: tileW,
            height: tileH,
            child: interactiveCard,
          );
        }

        final columns = <Widget>[];
        for (var col = 0; col < colCount; col++) {
          final topIndex = col < visibleCols
              ? col
              : firstPageCap + (col - visibleCols) * 2;
          final bottomIndex = col < visibleCols
              ? col + visibleCols
              : firstPageCap + (col - visibleCols) * 2 + 1;
          columns.add(
            Padding(
              padding: EdgeInsetsDirectional.only(
                end: col == colCount - 1 ? 0 : spacing,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  slotWidget(topIndex),
                  if (rowCount == 2) ...[
                    const SizedBox(height: spacing),
                    slotWidget(bottomIndex),
                  ],
                ],
              ),
            ),
          );
        }

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SingleChildScrollView(
              controller: _cardsScrollCtrl,
              scrollDirection: Axis.horizontal,
              clipBehavior: Clip.none,
              padding: const EdgeInsets.only(top: 6, bottom: 2),
              physics: needsScroll
                  ? const BouncingScrollPhysics()
                  : const NeverScrollableScrollPhysics(),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: columns,
              ),
            ),
            if (needsScroll) ...[
              const SizedBox(height: 8),
              Center(
                child: AnimatedBuilder(
                  animation: _cardsScrollCtrl,
                  builder: (ctx, _) {
                    double progress = 0;
                    if (_cardsScrollCtrl.hasClients &&
                        _cardsScrollCtrl.positions.length == 1 &&
                        _cardsScrollCtrl.position.hasContentDimensions) {
                      final maxExtent =
                          _cardsScrollCtrl.position.maxScrollExtent;
                      if (maxExtent > 0) {
                        progress =
                            (_cardsScrollCtrl.offset / maxExtent).clamp(0.0, 1.0);
                      }
                    }
                    const trackW = 54.0;
                    const thumbW = 22.0;
                    return Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: trackW,
                          height: 4,
                          decoration: BoxDecoration(
                            color: AppColors.borderOf(ctx),
                            borderRadius: BorderRadius.circular(99),
                          ),
                          child: Align(
                            alignment: AlignmentDirectional(
                              -1.0 + (2.0 * progress),
                              0,
                            ),
                            child: Container(
                              width: thumbW,
                              height: 4,
                              decoration: BoxDecoration(
                                color: AppColors.primaryOf(ctx),
                                borderRadius: BorderRadius.circular(99),
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _buildEditBanner(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Card(
        margin: EdgeInsets.zero,
        color: AppColors.primarySoftOf(context),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 6,
          ),
          child: Row(
            children: [
              Icon(
                Icons.drag_indicator_rounded,
                size: 18,
                color: AppColors.primaryOf(context),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  context.tr('اسحب البطاقات لتغيير مواقعها أو اضغط × للإزالة', 'Drag cards to reorder or tap × to remove'),
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              TextButton(
                onPressed: _resetToDefaults,
                child: Text(context.tr('افتراضي', 'Default')),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: () => setState(() => _editMode = false),
                child: Text(context.tr('تم', 'Done')),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final summary = ref.watch(summaryProvider);
    final currencies = ref.watch(currenciesProvider);
    final hidden = ref.watch(hideBalancesProvider);
    final settings = ref.watch(settingsProvider).valueOrNull ?? const {};
    final pendingReminders =
        ref.watch(pendingRemindersCountProvider).valueOrNull ?? 0;
    final alerts = ref.watch(alertsProvider).valueOrNull ?? const [];

    // إعادة مزامنة الصلاحيات ووضع المطاعم البسيط عند التغيير
    ref.watch(currentUserProvider);
    ref.watch(isOwnerProvider);
    ref.watch(workspaceModeProvider);
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final accountingMode = ref.watch(restaurantAccountingModeProvider);
    final simpleRestaurant = isRestaurant && !accountingMode;
    final todayOrdersCount = simpleRestaurant
        ? (ref.watch(todayRestaurantOrdersCountProvider).valueOrNull ?? 0)
        : 0;

    final activeTiles = _resolveActiveTiles(settings);
    final isDesktop = isDesktopLayout(context);

    if (isDesktop) {
      final curs = currencies.valueOrNull ?? kDefaultCurrencies;
      final effectiveCurs = curs.isEmpty ? kDefaultCurrencies : curs;
      final curIdx = _desktopCurrencyIdx.clamp(0, effectiveCurs.length - 1);
      final activeCur = effectiveCurs[curIdx];
      final recentTxs = ref.watch(recentTxProvider).valueOrNull ?? const <Tx>[];
      final accounts = ref.watch(allAccountsProvider).valueOrNull ?? const <Account>[];
      final cashboxes = ref.watch(cashboxesProvider).valueOrNull ?? const <Cashbox>[];
      final invSummary = ref.watch(inventorySummaryProvider).valueOrNull;

      return RefreshIndicator(
        onRefresh: () async => bump(ref),
        child: LayoutBuilder(
          builder: (context, constraints) {
            return summary.when(
              skipLoadingOnReload: true,
              skipLoadingOnRefresh: true,
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (e, _) => Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      EmptyState(
                        icon: Icons.error_outline,
                        title: 'تعذّر تحميل الملخّص',
                        message:
                            '${e.toString().length > 200 ? '${e.toString().substring(0, 200)}…' : e}',
                      ),
                      const SizedBox(height: 12),
                      FilledButton.icon(
                        onPressed: () => bump(ref),
                        icon: const Icon(Icons.refresh),
                        label: Text(context.tr('إعادة المحاولة', 'Retry')),
                      ),
                    ],
                  ),
                ),
              ),
              data: (s) => _buildDesktopDashboard(
                context,
                maxWidth: constraints.maxWidth,
                summary: s,
                currencies: effectiveCurs,
                activeCur: activeCur,
                activeCurIdx: curIdx,
                hidden: hidden,
                activeTiles: activeTiles,
                pendingReminders: pendingReminders,
                alerts: alerts,
                recentTxs: recentTxs,
                accounts: accounts,
                cashboxes: cashboxes,
                invSummary: invSummary,
                simpleRestaurant: simpleRestaurant,
                todayOrdersCount: todayOrdersCount,
              ),
            );
          },
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: () async => bump(ref),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final content = ListView(
            padding: const EdgeInsets.fromLTRB(14, 4, 14, 96),
            children: [
              summary.when(
                skipLoadingOnReload: true,
                skipLoadingOnRefresh: true,
                loading: () => const Padding(
                  padding: EdgeInsets.symmetric(vertical: 90),
                  child: Center(child: CircularProgressIndicator()),
                ),
                error: (e, _) => Padding(
                  padding: const EdgeInsets.symmetric(vertical: 40),
                  child: Column(
                    children: [
                      EmptyState(
                        icon: Icons.error_outline,
                        title: 'تعذّر تحميل الملخّص',
                        message:
                            '${e.toString().length > 200 ? '${e.toString().substring(0, 200)}…' : e}',
                      ),
                      const SizedBox(height: 12),
                      FilledButton.icon(
                        onPressed: () => bump(ref),
                        icon: const Icon(Icons.refresh),
                        label: Text(context.tr('إعادة المحاولة', 'Retry')),
                      ),
                    ],
                  ),
                ),
                data: (s) {
                  final curs = currencies.valueOrNull ?? kDefaultCurrencies;
                  final currencyCard = _CurrencyCard(
                    currencies: curs,
                    net: s.net,
                    owedToUs: s.owedToUs,
                    owedByUs: s.owedByUs,
                    salesByCurrency: s.salesByCurrency,
                    hidden: hidden,
                    desktopMode: false,
                    onToggleHidden: _toggleHiddenBalances,
                  );

                  final tilesGrid = _buildQuickCardsSection(
                    context,
                    activeTiles: activeTiles,
                    pendingReminders: pendingReminders,
                    compact: false,
                  );

                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      currencyCard,
                      if (simpleRestaurant) ...[
                        const SizedBox(height: 10),
                        Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: FilledButton.tonalIcon(
                            key: const ValueKey('dashboard_shift_close_mobile_btn'),
                            onPressed: () {
                              Sfx.tap();
                              showRestaurantShiftCloseSheet(context);
                            },
                            icon: const Icon(Icons.event_available_rounded, size: 18),
                            label: Text(context.tr('إقفال اليومية السريع', 'Quick Shift Close')),
                          ),
                        ),
                      ],
                      const SizedBox(height: 14),
                      QuickStartCard(onOpen: widget.onOpen),
                      if (_editMode) _buildEditBanner(context),
                      tilesGrid,
                    ],
                  );
                },
              ),
              const SizedBox(height: 18),
              _Alerts(onOpen: widget.onOpen),
              const SizedBox(height: 8),
              _Recent(onOpen: widget.onOpen),
            ],
          );

          return content;
        },
      ),
    );
  }

  Future<void> _toggleHiddenBalances() async {
    final next = !ref.read(hideBalancesProvider);
    ref.read(hideBalancesProvider.notifier).state = next;
    try {
      await ref
          .read(repoProvider)
          .setSetting('hideBalances', next ? '1' : '0');
    } catch (_) {}
  }

  Widget _buildDesktopDashboard(
    BuildContext context, {
    required double maxWidth,
    required Summary summary,
    required List<CurrencyDef> currencies,
    required CurrencyDef activeCur,
    required int activeCurIdx,
    required bool hidden,
    required List<_Tile> activeTiles,
    required int pendingReminders,
    required List<AccountWithBalance> alerts,
    required List<Tx> recentTxs,
    required List<Account> accounts,
    required List<Cashbox> cashboxes,
    required Map<String, double>? invSummary,
    bool simpleRestaurant = false,
    int todayOrdersCount = 0,
  }) {
    final primary = AppColors.primaryOf(context);
    final danger = AppColors.dangerOf(context);
    final green = AppColors.greenOf(context);
    final isDark = Theme.of(context).brightness == Brightness.dark;

    final owedToUs = summary.owedToUs[activeCur.code] ?? 0;
    final owedByUs = summary.owedByUs[activeCur.code] ?? 0;
    final netVal = summary.net[activeCur.code] ?? 0;
    final salesVal = summary.salesByCurrency[activeCur.code] ?? 0;

    final cashboxTotal = cashboxes
        .where((cb) => cb.active && cb.currency == activeCur.code)
        .fold<double>(0, (sum, cb) => sum + cb.currentBalance);
    final invVal = invSummary?['value'] ?? 0;

    String moneyStr(double v, [CurrencyDef? cur]) {
      if (hidden) return '••••••';
      final c = cur ?? activeCur;
      return Fmt.money(v, c.decimal);
    }



    final heroRow = simpleRestaurant
        ? (maxWidth >= 600
            ? Row(
                children: [
                  Expanded(
                    child: DesktopHeroStatCard(
                      title: context.tr('مبيعات اليوم'),
                      value: moneyStr(salesVal),
                      currencyLabel: '${activeCur.name} (${activeCur.symbol})',
                      icon: Icons.point_of_sale_rounded,
                      color: green,
                      tintBackground: isDark
                          ? Color.alphaBlend(
                              green.withValues(alpha: 0.14),
                              AppColors.dSurface,
                            )
                          : const Color(0xFFECFDF5),
                      onTap: () => widget.onOpen?.call(AppScreen.transactions),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: DesktopHeroStatCard(
                      title: context.tr('عدد الطلبات اليوم'),
                      value: hidden ? '•••' : '$todayOrdersCount',
                      currencyLabel: context.tr('طلب'),
                      icon: Icons.receipt_long_rounded,
                      color: primary,
                      tintBackground: isDark
                          ? Color.alphaBlend(
                              primary.withValues(alpha: 0.14),
                              AppColors.dSurface,
                            )
                          : const Color(0xFFEFF6FF),
                      onTap: () => widget.onOpen?.call(AppScreen.transactions),
                    ),
                  ),
                ],
              )
            : Column(
                children: [
                  DesktopHeroStatCard(
                    title: context.tr('مبيعات اليوم'),
                    value: moneyStr(salesVal),
                    currencyLabel: '${activeCur.name} (${activeCur.symbol})',
                    icon: Icons.point_of_sale_rounded,
                    color: green,
                    onTap: () => widget.onOpen?.call(AppScreen.transactions),
                  ),
                  const SizedBox(height: 10),
                  DesktopHeroStatCard(
                    title: context.tr('عدد الطلبات اليوم'),
                    value: hidden ? '•••' : '$todayOrdersCount',
                    currencyLabel: context.tr('طلب'),
                    icon: Icons.receipt_long_rounded,
                    color: primary,
                    onTap: () => widget.onOpen?.call(AppScreen.transactions),
                  ),
                ],
              ))
        : (maxWidth >= 600
            ? Row(
                children: [
                  Expanded(
                    child: DesktopHeroStatCard(
                      title: context.tr('لك'),
                      value: moneyStr(owedToUs),
                      currencyLabel: '${activeCur.name} (${activeCur.symbol})',
                      icon: Icons.account_balance_wallet_rounded,
                      color: primary,
                      tintBackground: isDark
                          ? Color.alphaBlend(
                              primary.withValues(alpha: 0.14),
                              AppColors.dSurface,
                            )
                          : const Color(0xFFEFF6FF),
                      onTap: () => widget.onOpen?.call(AppScreen.accounts),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: DesktopHeroStatCard(
                      title: context.tr('عليك'),
                      value: moneyStr(owedByUs),
                      currencyLabel: '${activeCur.name} (${activeCur.symbol})',
                      icon: Icons.account_balance_wallet_rounded,
                      color: danger,
                      tintBackground: isDark
                          ? Color.alphaBlend(
                              danger.withValues(alpha: 0.14),
                              AppColors.dSurface,
                            )
                          : const Color(0xFFFEF2F2),
                      onTap: () => widget.onOpen?.call(AppScreen.suppliers),
                    ),
                  ),
                ],
              )
            : Column(
                children: [
                  DesktopHeroStatCard(
                    title: context.tr('لك'),
                    value: moneyStr(owedToUs),
                    currencyLabel: '${activeCur.name} (${activeCur.symbol})',
                    icon: Icons.account_balance_wallet_rounded,
                    color: primary,
                    onTap: () => widget.onOpen?.call(AppScreen.accounts),
                  ),
                  const SizedBox(height: 10),
                  DesktopHeroStatCard(
                    title: context.tr('عليك'),
                    value: moneyStr(owedByUs),
                    currencyLabel: '${activeCur.name} (${activeCur.symbol})',
                    icon: Icons.account_balance_wallet_rounded,
                    color: danger,
                    onTap: () => widget.onOpen?.call(AppScreen.suppliers),
                  ),
                ],
              ));

    // جدول آخر العمليات على طراز الصورة المرجعية
    final shownTxs = recentTxs.take(6).toList();
    final recentTable = DesktopDataTable(
      horizontalPadding: 14,
      rowMinHeight: 46,
      headerBar: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Row(
          children: [
            Icon(Icons.history_rounded, size: 19, color: AppColors.textOf(context)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                context.tr('آخر العمليات'),
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w900,
                  color: AppColors.textOf(context),
                ),
              ),
            ),
            TextButton.icon(
              onPressed: () => widget.onOpen?.call(AppScreen.transactions),
              icon: const Icon(Icons.arrow_forward_rounded, size: 16),
              label: Text(context.tr('عرض الكل')),
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                textStyle: const TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ],
        ),
      ),
      columns: const [
        DesktopTableColumn(
          label: '#',
          minWidth: 40,
          flex: 1,
          alignment: Alignment.center,
        ),
        DesktopTableColumn(
          label: 'التاريخ',
          minWidth: 135,
          flex: 2,
          alignment: Alignment.center,
        ),
        DesktopTableColumn(
          label: 'النوع',
          minWidth: 100,
          flex: 2,
          alignment: Alignment.center,
        ),
        DesktopTableColumn(
          label: 'العميل / الحساب',
          minWidth: 155,
          flex: 3,
          alignment: Alignment.center,
        ),
        DesktopTableColumn(
          label: 'المبلغ',
          minWidth: 112,
          flex: 2,
          alignment: Alignment.center,
        ),
        DesktopTableColumn(
          label: 'الحالة',
          minWidth: 94,
          flex: 1,
          alignment: Alignment.center,
        ),
      ],
      rows: [
        for (var i = 0; i < shownTxs.length; i++)
          () {
            final tx = shownTxs[i];
            final c = currencies.firstWhere(
              (x) => x.code == tx.currency,
              orElse: () => activeCur,
            );
            final acc = accounts.where((a) => a.id == tx.accountId).toList();
            final rawAccName = acc.isEmpty ? '' : acc.first.name.trim();
            final customCustName = (tx.customCustomerName ?? '').trim();
            final partyName = rawAccName.isEmpty
                ? (tx.type == OpType.transfer
                    ? context.tr('تحويل', 'Transfer')
                    : (customCustName.isNotEmpty
                        ? customCustName
                        : context.tr('عميل نقدي')))
                : rawAccName;
            final grp = opGroup(tx.type);
            final typeColor = switch (tx.type) {
              OpType.revenue => primary,
              OpType.inflow => green,
              OpType.expense => const Color(0xFFEA580C),
              OpType.outflow => const Color(0xFFEA580C),
              OpType.credit => const Color(0xFF7C3AED),
              OpType.debit => const Color(0xFF0284C7),
              OpType.transfer => const Color(0xFF0D9488),
              OpType.settle => AppColors.text2Of(context),
            };
            final amountColor = grp == 'inflow'
                ? green
                : (grp == 'outflow' ? danger : AppColors.textOf(context));

            return DesktopTableRowData(
              onTap: () => widget.onOpen?.call(AppScreen.transactions),
              cells: [
                Text(
                  '${i + 1}',
                  style: desktopTabularStyle(
                    context,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: AppColors.text2Of(context),
                  ),
                ),
                Text(
                  Fmt.dateTime(tx.date),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: desktopTabularStyle(
                    context,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: AppColors.text2Of(context),
                  ),
                ),
                DesktopStatusBadge(
                  label: context.tr(tx.type.label),
                  color: typeColor,
                ),
                Text(
                  partyName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                    color: AppColors.textOf(context),
                  ),
                ),
                Text(
                  hidden
                      ? '••••••'
                      : '${Fmt.money(tx.amount, c.decimal)} ${c.symbol}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: desktopTabularStyle(
                    context,
                    fontSize: 13,
                    fontWeight: FontWeight.w900,
                    color: amountColor,
                  ),
                ),
                DesktopStatusBadge(
                  label: context.tr('ناجحة'),
                  icon: Icons.check_circle_rounded,
                  color: green,
                ),
              ],
            );
          }(),
      ],
      emptyState: const Padding(
        padding: EdgeInsets.symmetric(vertical: 28),
        child: EmptyState(
          icon: Icons.receipt_long_outlined,
          title: 'لا توجد عمليات بعد',
          message: 'ابدأ بتسجيل أول عملية مالية',
        ),
      ),
    );

    // البطاقات الثلاث السفلية على طراز الصورة 5
    final quickActionsPanel = DesktopPanel(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.bolt_rounded, size: 18, color: primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  context.tr('العمليات السريعة'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w900,
                    color: AppColors.textOf(context),
                  ),
                ),
              ),
              if (simpleRestaurant) ...[
                FilledButton.tonalIcon(
                  key: const ValueKey('dashboard_shift_close_btn'),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  ),
                  onPressed: () {
                    Sfx.tap();
                    showRestaurantShiftCloseSheet(context);
                  },
                  icon: const Icon(Icons.event_available_rounded, size: 16),
                  label: Text(
                    context.tr('إقفال اليومية', 'Close Shift'),
                    style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800),
                  ),
                ),
                const SizedBox(width: 4),
              ],
              IconButton(
                visualDensity: VisualDensity.compact,
                iconSize: 18,
                tooltip: context.tr('إضافة بطاقة'),
                onPressed: () => _openAddTileSheet(activeTiles),
                icon: Icon(Icons.add_circle_outline_rounded, color: primary),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                ),
                onPressed: () {
                  Sfx.tap();
                  setState(() => _editMode = !_editMode);
                },
                child: Text(
                  _editMode ? context.tr('تم') : context.tr('تخصيص'),
                  style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ],
          ),
          if (_editMode) _buildEditBanner(context),
          const SizedBox(height: 8),
          SizedBox(
            height: 92,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: activeTiles.length,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (ctx, idx) {
                final t = activeTiles[idx];
                final badge = t.id == 'reminders' ? pendingReminders : 0;
                return SizedBox(
                  width: 92,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Positioned.fill(
                        child: Material(
                          color: AppColors.surface2Of(context),
                          borderRadius: BorderRadius.circular(12),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(12),
                            onTap: () {
                              if (_editMode) return;
                              widget.onOpen?.call(t.target);
                            },
                            onLongPress: () {
                              Sfx.tap();
                              setState(() => _editMode = true);
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: _editMode
                                      ? primary.withValues(alpha: 0.45)
                                      : AppColors.borderOf(context),
                                ),
                              ),
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Badge(
                                    isLabelVisible: badge > 0 && !_editMode,
                                    label: Text('$badge'),
                                    child: Icon(
                                      t.icon,
                                      size: 24,
                                      color: primary,
                                    ),
                                  ),
                                  const SizedBox(height: 7),
                                  Text(
                                    context.tr(t.label),
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w800,
                                      height: 1.15,
                                      color: AppColors.textOf(context),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (_editMode)
                        PositionedDirectional(
                          top: -4,
                          end: -4,
                          child: InkWell(
                            onTap: () {
                              Sfx.tap();
                              final next = activeTiles
                                  .where((x) => x.id != t.id)
                                  .map((x) => x.id)
                                  .toList();
                              _persistLayout(next);
                            },
                            child: Container(
                              width: 20,
                              height: 20,
                              decoration: BoxDecoration(
                                color: danger,
                                shape: BoxShape.circle,
                              ),
                              child: const Icon(
                                Icons.close_rounded,
                                size: 12,
                                color: Colors.white,
                              ),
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

    final latestReportsPanel = DesktopPanel(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.description_outlined, size: 18, color: primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  context.tr('أحدث التقارير'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w900,
                    color: AppColors.textOf(context),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          _DesktopReportLinkRow(
            icon: Icons.trending_up_rounded,
            label: context.tr('تقرير المبيعات'),
            onTap: () {
              ref.read(reportTabProvider.notifier).state = ReportTab.detail;
              widget.onOpen?.call(AppScreen.reports);
            },
          ),
          Divider(height: 1, color: AppColors.borderOf(context)),
          _DesktopReportLinkRow(
            icon: Icons.shopping_cart_outlined,
            label: context.tr('تقرير المشتريات'),
            onTap: () {
              ref.read(reportTabProvider.notifier).state = ReportTab.pl;
              widget.onOpen?.call(AppScreen.reports);
            },
          ),
          Divider(height: 1, color: AppColors.borderOf(context)),
          _DesktopReportLinkRow(
            icon: Icons.receipt_long_outlined,
            label: context.tr('تقرير الحسابات'),
            onTap: () {
              ref.read(reportTabProvider.notifier).state = ReportTab.account;
              widget.onOpen?.call(AppScreen.reports);
            },
          ),
        ],
      ),
    );

    final balancesPanel = DesktopPanel(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.bar_chart_rounded, size: 18, color: primary),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  context.tr('أرصدة الحسابات'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w900,
                    color: AppColors.textOf(context),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          _DesktopBalanceRow(
            label: context.tr('العملاء'),
            value: hidden
                ? '••••••'
                : '${Fmt.money(owedToUs, activeCur.decimal)} ${activeCur.symbol}',
            valueColor: AppColors.textOf(context),
            onTap: () => widget.onOpen?.call(AppScreen.accounts),
          ),
          Divider(height: 1, color: AppColors.borderOf(context)),
          _DesktopBalanceRow(
            label: context.tr('الموردون'),
            value: hidden
                ? '••••••'
                : '${Fmt.money(owedByUs, activeCur.decimal)} ${activeCur.symbol}',
            valueColor: danger,
            onTap: () => widget.onOpen?.call(AppScreen.suppliers),
          ),
          Divider(height: 1, color: AppColors.borderOf(context)),
          _DesktopBalanceRow(
            label: context.tr('الصندوق'),
            value: hidden
                ? '••••••'
                : '${Fmt.money(cashboxTotal, activeCur.decimal)} ${activeCur.symbol}',
            valueColor: green,
            onTap: () => widget.onOpen?.call(AppScreen.cashboxes),
          ),
          if (invVal > 0) ...[
            Divider(height: 1, color: AppColors.borderOf(context)),
            _DesktopBalanceRow(
              label: context.tr('المخزون'),
              value: hidden
                  ? '••••••'
                  : '${Fmt.money(invVal, activeCur.decimal)} ${activeCur.symbol}',
              valueColor: primary,
              onTap: () => widget.onOpen?.call(AppScreen.inventory),
            ),
          ],
        ],
      ),
    );

    final Widget bentoBottom;
    if (maxWidth >= 920) {
      bentoBottom = Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(flex: simpleRestaurant ? 58 : 42, child: quickActionsPanel),
          const SizedBox(width: 12),
          Expanded(flex: simpleRestaurant ? 42 : 28, child: latestReportsPanel),
          if (!simpleRestaurant) ...[
            const SizedBox(width: 12),
            Expanded(flex: 30, child: balancesPanel),
          ],
        ],
      );
    } else if (maxWidth >= 640) {
      bentoBottom = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          quickActionsPanel,
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: latestReportsPanel),
              if (!simpleRestaurant) ...[
                const SizedBox(width: 12),
                Expanded(child: balancesPanel),
              ],
            ],
          ),
        ],
      );
    } else {
      bentoBottom = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          quickActionsPanel,
          const SizedBox(height: 12),
          latestReportsPanel,
          if (!simpleRestaurant) ...[
            const SizedBox(height: 12),
            balancesPanel,
          ],
        ],
      );
    }

    return ListView(
      padding: const EdgeInsets.fromLTRB(4, 2, 4, 22),
      children: [
        QuickStartCard(onOpen: widget.onOpen),
        // شريط العملات والملخّص السريع + زر إخفاء الأرصدة
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.spaceBetween,
          children: [
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (var i = 0; i < currencies.length; i++)
                  InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () => setState(() => _desktopCurrencyIdx = i),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: i == activeCurIdx
                            ? primary
                            : AppColors.surfaceOf(context),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: i == activeCurIdx
                              ? primary
                              : AppColors.borderOf(context),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(currencies[i].flag,
                              style: const TextStyle(fontSize: 13)),
                          const SizedBox(width: 5),
                          Text(
                            currencies[i].code,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w800,
                              color: i == activeCurIdx
                                  ? Colors.white
                                  : AppColors.textOf(context),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                DesktopStatusBadge(
                  label:
                      '${context.tr('صافي الرصيد')}: ${hidden ? '••••••' : '${Fmt.money(netVal, activeCur.decimal)} ${activeCur.symbol}'}',
                  color: netVal >= 0 ? primary : danger,
                ),
                if (salesVal > 0)
                  DesktopStatusBadge(
                    label:
                        '${context.tr('المبيعات')}: ${hidden ? '••••••' : '${Fmt.money(salesVal, activeCur.decimal)} ${activeCur.symbol}'}',
                    color: green,
                  ),
                Material(
                  color: AppColors.surfaceOf(context),
                  borderRadius: BorderRadius.circular(10),
                  child: InkWell(
                    key: const ValueKey('toggle_hide_balances_btn'),
                    borderRadius: BorderRadius.circular(10),
                    onTap: _toggleHiddenBalances,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: AppColors.borderOf(context)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            hidden
                                ? Icons.visibility_outlined
                                : Icons.visibility_off_outlined,
                            size: 16,
                            color: primary,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            hidden ? context.tr('إظهار') : context.tr('إخفاء'),
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w800,
                              color: AppColors.text2Of(context),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 12),
        heroRow,
        if (alerts.isNotEmpty) ...[
          const SizedBox(height: 12),
          DesktopPanel(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: _Alerts(onOpen: widget.onOpen),
          ),
        ],
        const SizedBox(height: 14),
        recentTable,
        const SizedBox(height: 14),
        bentoBottom,
      ],
    );
  }
}

class _DesktopReportLinkRow extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  const _DesktopReportLinkRow({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 9),
        child: Row(
          children: [
            Icon(icon, size: 17, color: AppColors.text2Of(context)),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  color: AppColors.textOf(context),
                ),
              ),
            ),
            Icon(
              Icons.chevron_right_rounded,
              size: 18,
              color: AppColors.text3Of(context),
            ),
          ],
        ),
      ),
    );
  }
}

class _DesktopBalanceRow extends StatelessWidget {
  final String label;
  final String value;
  final Color valueColor;
  final VoidCallback? onTap;

  const _DesktopBalanceRow({
    required this.label,
    required this.value,
    required this.valueColor,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
        child: Row(
          children: [
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  color: AppColors.text2Of(context),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              value,
              style: desktopTabularStyle(
                context,
                fontSize: 13.5,
                fontWeight: FontWeight.w900,
                color: valueColor,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ===========================================================================
// بطاقة العملات — سحب أفقي بين العملات داخل نفس البطاقة.
// ===========================================================================

class _CurrencyCard extends StatefulWidget {
  final List<CurrencyDef> currencies;
  final Map<String, double> net;
  final Map<String, double> owedToUs; // مستحق لنا (عليه)
  final Map<String, double> owedByUs; // مستحق علينا (له)
  final Map<String, double> salesByCurrency; // إجمالي المبيعات لكل عملة
  final bool hidden;
  final bool desktopMode;
  final VoidCallback? onToggleHidden;
  const _CurrencyCard({
    required this.currencies,
    required this.net,
    required this.owedToUs,
    required this.owedByUs,
    this.salesByCurrency = const {},
    required this.hidden,
    this.desktopMode = false,
    this.onToggleHidden,
  });

  @override
  State<_CurrencyCard> createState() => _CurrencyCardState();
}

class _CurrencyCardState extends State<_CurrencyCard> {
  final _controller = PageController();
  int _page = 0;

  (Color, Color, Color, Color) _themePalette(
    String code,
    BuildContext context,
  ) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final fg = switch (code) {
      'SAR' => AppColors.infoOf(context),
      'USD' => AppColors.violetOf(context),
      _ => AppColors.primaryOf(context),
    };
    final soft = switch (code) {
      'SAR' => AppColors.infoSoftOf(context),
      'USD' => AppColors.violetSoftOf(context),
      _ => AppColors.primarySoftOf(context),
    };
    final g2 = Color.lerp(soft, fg, dark ? .16 : .08)!;
    final badge = Color.lerp(soft, fg, dark ? .26 : .14)!;
    return (fg, soft, g2, badge);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final curs = widget.currencies.isEmpty
        ? kDefaultCurrencies
        : widget.currencies;
    return Column(
      children: [
        SizedBox(
          height: 156,
          child: PageView.builder(
            controller: _controller,
            onPageChanged: (i) => setState(() => _page = i),
            itemCount: curs.length,
            itemBuilder: (context, i) {
              final c = curs[i];
              final (fg, g1, g2, badgeBg) = _themePalette(c.code, context);
              final netV = widget.net[c.code] ?? 0;
              final toUs = widget.owedToUs[c.code] ?? 0;
              final byUs = widget.owedByUs[c.code] ?? 0;
              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(13, 9, 13, 7),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topRight,
                      end: Alignment.bottomLeft,
                      colors: [g1, g2],
                    ),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: fg.withValues(alpha: .12)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            width: 30,
                            height: 30,
                            decoration: BoxDecoration(
                              color: badgeBg,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Icon(
                              Icons.account_balance_wallet_rounded,
                              color: fg,
                              size: 16,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(c.flag, style: const TextStyle(fontSize: 18)),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '${c.name} (${c.symbol})',
                              style: TextStyle(
                                color: fg,
                                fontWeight: FontWeight.w800,
                                fontSize: 13,
                                fontFamily: uiFontFamily,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 3),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Expanded(
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.baseline,
                              textBaseline: TextBaseline.alphabetic,
                              children: [
                                Flexible(
                                  child: Text(
                                    widget.hidden
                                        ? '••••••'
                                        : Fmt.money(netV, c.decimal),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 24,
                                      fontWeight: FontWeight.w900,
                                      color: AppColors.textOf(context),
                                      letterSpacing: .5,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 7),
                                Text(
                                  c.symbol,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w800,
                                    color: fg,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (widget.onToggleHidden != null)
                            Material(
                              color: badgeBg,
                              borderRadius: BorderRadius.circular(10),
                              child: InkWell(
                                key: const ValueKey('toggle_hide_balances_btn'),
                                borderRadius: BorderRadius.circular(10),
                                onTap: widget.onToggleHidden,
                                child: Padding(
                                  padding: const EdgeInsets.all(6),
                                  child: Icon(
                                    widget.hidden
                                        ? Icons.visibility_outlined
                                        : Icons.visibility_off_outlined,
                                    size: 18,
                                    color: fg,
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      Row(
                        children: [
                          Expanded(
                            child: _AmountPill(
                              label: context.tr('لك'),
                              arrow: Icons.arrow_upward_rounded,
                              value: toUs,
                              currency: c,
                              hidden: widget.hidden,
                              positive: true,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: _AmountPill(
                              label: context.tr('عليك'),
                              arrow: Icons.arrow_downward_rounded,
                              value: byUs,
                              currency: c,
                              hidden: widget.hidden,
                              positive: false,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
        const SizedBox(height: 6),
        Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (widget.desktopMode && curs.length > 1)
              IconButton(
                visualDensity: VisualDensity.compact,
                iconSize: 18,
                tooltip: context.tr('العملة السابقة'),
                onPressed: _page > 0
                    ? () => _controller.previousPage(
                          duration: const Duration(milliseconds: 220),
                          curve: Curves.easeOut,
                        )
                    : null,
                icon: const Icon(Icons.chevron_left_rounded),
              ),
            for (var i = 0; i < curs.length; i++)
              AnimatedContainer(
                duration: const Duration(milliseconds: 250),
                margin: const EdgeInsets.symmetric(horizontal: 3),
                width: i == _page ? 20 : 7,
                height: 7,
                decoration: BoxDecoration(
                  color: i == _page
                      ? AppColors.primaryOf(context)
                      : AppColors.borderOf(context),
                  borderRadius: BorderRadius.circular(99),
                ),
              ),
            if (widget.desktopMode && curs.length > 1)
              IconButton(
                visualDensity: VisualDensity.compact,
                iconSize: 18,
                tooltip: context.tr('العملة التالية'),
                onPressed: _page < curs.length - 1
                    ? () => _controller.nextPage(
                          duration: const Duration(milliseconds: 220),
                          curve: Curves.easeOut,
                        )
                    : null,
                icon: const Icon(Icons.chevron_right_rounded),
              ),
          ],
        ),
        const SizedBox(height: 2),
        Text(
          widget.desktopMode
              ? context.tr('تنقّل بين العملات بالأسهم أو السحب')
              : context.tr('اسحب البطاقة يميناً أو يساراً للتنقل بين العملات'),
          style: TextStyle(fontSize: 11, color: AppColors.text3Of(context)),
        ),
      ],
    );
  }
}

class _AmountPill extends StatelessWidget {
  final String label;
  final IconData arrow;
  final double value;
  final CurrencyDef currency;
  final bool hidden;
  final bool positive;
  const _AmountPill({
    required this.label,
    required this.arrow,
    required this.value,
    required this.currency,
    required this.hidden,
    required this.positive,
  });

  @override
  Widget build(BuildContext context) {
    final color = positive
        ? AppColors.greenOf(context)
        : AppColors.dangerOf(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(
        color: AppColors.surfaceOf(context),
        borderRadius: BorderRadius.circular(13),
        boxShadow: [
          BoxShadow(
            color: AppColors.textOf(context).withValues(alpha: .05),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        children: [
          Container(
            width: 21,
            height: 21,
            decoration: BoxDecoration(
              color: color.withValues(alpha: .14),
              borderRadius: BorderRadius.circular(9),
            ),
            child: Icon(arrow, size: 13, color: color),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10,
                    color: AppColors.text3Of(context),
                    fontWeight: FontWeight.w700,
                  ),
                ),
                Text(
                  hidden
                      ? '••••'
                      : '${Fmt.money(value, currency.decimal)} ${currency.symbol}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                    color: AppColors.textOf(context),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ===========================================================================
// عناصر الأيقونات والبطاقات القابلة للتخصيص
// ===========================================================================

class _Tile {
  final String id;
  final String label;
  final String subtitle;
  final IconData icon;
  final Color g1;
  final Color g2;
  final AppScreen target;
  const _Tile({
    required this.id,
    required this.label,
    required this.subtitle,
    required this.icon,
    required this.g1,
    required this.g2,
    required this.target,
  });
}

class _FeatureTile extends StatelessWidget {
  final _Tile tile;
  final bool big;
  final int badgeCount;
  final bool editMode;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onRemove;
  const _FeatureTile({
    required this.tile,
    required this.onTap,
    this.big = true,
    this.badgeCount = 0,
    this.editMode = false,
    this.onLongPress,
    this.onRemove,
  });

  @override
  Widget build(BuildContext context) {
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned.fill(
          child: Material(
            color: AppColors.surfaceOf(context),
            borderRadius: BorderRadius.circular(18),
            child: InkWell(
              borderRadius: BorderRadius.circular(18),
              onTap: onTap,
              onLongPress: onLongPress,
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(
                    color: editMode
                        ? AppColors.primaryOf(context).withValues(alpha: 0.55)
                        : AppColors.borderOf(context),
                    width: editMode ? 1.5 : 1,
                  ),
                ),
                padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Badge(
                      isLabelVisible: badgeCount > 0 && !editMode,
                      label: Text('$badgeCount'),
                      child: Container(
                        width: big ? 48 : 42,
                        height: big ? 48 : 42,
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [tile.g1, tile.g2],
                          ),
                          borderRadius: BorderRadius.circular(15),
                          boxShadow: [
                            BoxShadow(
                              color: tile.g2.withValues(alpha: .28),
                              blurRadius: 10,
                              offset: const Offset(0, 4),
                            ),
                          ],
                        ),
                        alignment: Alignment.center,
                        child: Icon(
                          tile.icon,
                          color: Colors.white,
                          size: big ? 24 : 20,
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      context.tr(tile.label),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: big ? 11.5 : 11,
                        height: 1.15,
                        fontWeight: FontWeight.w800,
                        color: AppColors.textOf(context),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (editMode && onRemove != null)
          PositionedDirectional(
            top: -5,
            end: -5,
            child: InkWell(
              onTap: onRemove,
              borderRadius: BorderRadius.circular(12),
              child: Container(
                width: 24,
                height: 24,
                decoration: BoxDecoration(
                  color: AppColors.dangerOf(context),
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: AppColors.surfaceOf(context),
                    width: 2,
                  ),
                ),
                child: const Icon(
                  Icons.close_rounded,
                  size: 14,
                  color: Colors.white,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _AddCardTile extends StatelessWidget {
  final VoidCallback onTap;
  final bool compact;
  const _AddCardTile({required this.onTap, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final primary = AppColors.primaryOf(context);
    final boxSize = compact ? 44.0 : 50.0;
    return Material(
      color: AppColors.surface2Of(context),
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: primary.withValues(alpha: 0.35),
              width: 1.2,
            ),
          ),
          padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: boxSize,
                height: boxSize,
                decoration: BoxDecoration(
                  color: primary.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(16),
                ),
                alignment: Alignment.center,
                child: Icon(
                  Icons.add_rounded,
                  color: primary,
                  size: compact ? 24 : 30,
                ),
              ),
              const SizedBox(height: 7),
              Text(
                context.tr('إضافة بطاقة', 'Add card'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: compact ? 12 : 12.5,
                  fontWeight: FontWeight.w800,
                  color: primary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ===========================================================================
// التنبيهات وآخر العمليات
// ===========================================================================

class _Alerts extends ConsumerWidget {
  final void Function(AppScreen)? onOpen;
  const _Alerts({this.onOpen});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final alerts = ref.watch(alertsProvider).valueOrNull ?? [];
    final curs =
        ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;

    if (alerts.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SectionTitle('تنبيهات الديون'),
        Card(
          child: Column(
            children: alerts.map((a) {
              final c = curs.firstWhere(
                (x) => x.code == a.account.currency,
                orElse: () => kDefaultCurrencies.first,
              );
              return ListTile(
                leading: Icon(
                  Icons.warning_amber_rounded,
                  color: AppColors.accentOf(context),
                ),
                title: Text(
                  a.account.name,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                subtitle: Text(
                  context.tr(
                    'تجاوز الحد الائتماني (${Fmt.money(a.account.creditLimit ?? 0, c.decimal)} ${c.symbol})',
                    'Credit limit exceeded (${Fmt.money(a.account.creditLimit ?? 0, c.decimal)} ${c.symbol})',
                  ),
                  style: const TextStyle(fontSize: 13.5),
                ),
                trailing: Text(
                  '${Fmt.money(a.balance, c.decimal)} ${c.symbol}',
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w800,
                    color: AppColors.accentOf(context),
                  ),
                ),
              );
            }).toList(),
          ),
        ),
        const SizedBox(height: 10),
      ],
    );
  }
}

class _Recent extends ConsumerWidget {
  final void Function(AppScreen)? onOpen;
  const _Recent({this.onOpen});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final txs = ref.watch(recentTxProvider).valueOrNull ?? [];
    final accounts = ref.watch(allAccountsProvider).valueOrNull ?? [];
    final curs =
        ref.watch(currenciesProvider).valueOrNull ?? kDefaultCurrencies;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SectionTitle(
          'آخر العمليات',
          actionLabel: txs.isEmpty ? null : 'عرض الكل',
          onAction: () => onOpen?.call(AppScreen.transactions),
        ),
        if (txs.isEmpty)
          const Card(
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: 26),
              child: EmptyState(
                icon: Icons.receipt_long_outlined,
                title: 'لا توجد عمليات بعد',
                message: 'ابدأ بتسجيل أول عملية مالية',
              ),
            ),
          )
        else
          Card(
            child: Column(
              children: [
                for (var i = 0; i < txs.length; i++) ...[
                  if (i > 0) const Divider(height: 1, indent: 56),
                  _TxRow(tx: txs[i], accounts: accounts, currencies: curs),
                ],
              ],
            ),
          ),
      ],
    );
  }
}

class _TxRow extends StatelessWidget {
  final dynamic tx;
  final List accounts;
  final List<CurrencyDef> currencies;
  const _TxRow({
    required this.tx,
    required this.accounts,
    required this.currencies,
  });

  @override
  Widget build(BuildContext context) {
    final c = currencies.firstWhere(
      (x) => x.code == tx.currency,
      orElse: () => kDefaultCurrencies.first,
    );
    final acc = accounts.where((a) => a.id == tx.accountId).toList();
    final rawAccName = acc.isEmpty ? '' : '${acc.first.name}'.trim();
    final customCustName = '${tx.customCustomerName ?? ''}'.trim();
    final name = rawAccName.isEmpty
        ? (tx.type == OpType.transfer
            ? context.tr('تحويل', 'Transfer')
            : (customCustName.isNotEmpty
                ? customCustName
                : context.tr('عميل نقدي')))
        : rawAccName;
    final group = opGroup(tx.type);
    final color = group == 'inflow'
        ? AppColors.greenOf(context)
        : (group == 'outflow'
              ? AppColors.dangerOf(context)
              : AppColors.primaryOf(context));

    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 2),
      leading: Container(
        width: 38,
        height: 38,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(tx.type.icon, style: const TextStyle(fontSize: 20)),
      ),
      title: Text(
        name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
      ),
      subtitle: Text(
        '${context.tr(tx.type.label)} · ${Fmt.date(tx.date)}'
        '${tx.description.isEmpty ? '' : ' · ${tx.description}'}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 13),
      ),
      trailing: Text(
        '${Fmt.money(tx.amount, c.decimal)} ${c.symbol}',
        style: TextStyle(
          fontSize: 16.5,
          fontWeight: FontWeight.w800,
          color: AppColors.textOf(context),
        ),
      ),
    );
  }
}
