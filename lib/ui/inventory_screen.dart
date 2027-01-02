import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:printing/printing.dart';
import 'package:share_plus/share_plus.dart';

import '../core/business_activity.dart';
import '../core/desktop.dart';
import '../core/format.dart';
import '../core/category_tree.dart';
import '../core/icon_catalog.dart';
import '../core/l10n.dart';
import '../core/media_paths.dart';
import '../core/models.dart';
import '../core/rbac.dart';
import '../core/pdf_fonts.dart';
import '../core/theme.dart';
import '../data/catalog_portability.dart';
import '../data/pos_cart.dart';
import '../data/providers.dart';
import '../core/item_search.dart';
import '../data/sync/catalog_recovery_service.dart';
import '../data/sync/subscription_guard.dart';
import '../data/sync/sync_activity.dart';
import '../data/sync/sync_engine.dart';
import 'barcode_scanner.dart';
import 'desktop_widgets.dart';
import 'hierarchy_filter.dart';
import 'calculator.dart';
import 'item_conflict_dialog.dart';
import 'item_stock_history.dart';
import 'pos_items_grid.dart'
    show PosItemTile, showPosItemImagePreviewDialog;
import 'widgets.dart';
import 'widgets/first_visit_tip.dart';
import 'widgets/image_crop_dialog.dart';

/// مزود عام لتفعيل تبويب «قسم النواقص» مباشرة عند فتح شاشة المخزون.
final inventoryShortagesModeProvider = StateProvider<bool>((ref) => false);

/// هل الصنف ضمن النواقص (وصل أو نزل تحت حد التنبيه أو نفدت كميته)؟
bool isShortageItem(Item it) =>
    !it.isDeleted &&
    !it.archived &&
    !it.excludeFromShortages &&
    (it.low || it.out);


/// شاشة بيانات الأصناف والفئات فقط.
///
/// تبدأ الفئات/الأقسام هنا أولًا. يمكن إنشاء عدد غير محدود من الفئات،
/// ثم إضافة الأصناف داخل كل فئة. لا تُسجّل هذه الشاشة شراءً أو بيعًا أو
/// مرتجعًا أو تسوية أو أي حركة مخزنية؛ فهي مخصّصة للبيانات الأساسية فقط.
// ══════════════════════════════════════════════════════════════════════════
// (2026-09-22) تطوير شاشة المخزون والأصناف
//   • شريط أدوات: بحث نصي لحظي + زر كاميرا لمسح الباركود.
//   • فلاتر شجرية: فئات رئيسية (Chips) ← فئات فرعية («الكل» + الأبناء).
//   • فرز متقدم بتسعة معايير، يُطبَّق محلياً فوراً بلا شبكة.
//   • نمطا عرض: قائمة تفصيلية / شبكة بطاقات، مع حفظ التفضيل محلياً.
// ══════════════════════════════════════════════════════════════════════════

/// مفتاح حفظ نمط العرض المفضل في جدول settings.
const String kInventoryViewModeKey = 'inventory.viewMode';

/// مفتاح حفظ حالة إظهار/طي شريط تقييم المخزون المالي (مطوي افتراضياً).
const String kInventoryShowValuationKey = 'inventory.showValuation';

// (kGeneralSectionId مُعرَّف في core/models.dart — تجميعة «عام» للفئات
// بلا قسم، وتُستخدم في المخزون ونقطة البيع).

/// معايير الفرز المتاحة في شاشة الأصناف.
enum _SortKey {
  nameAsc('الاسم (أ - ي)', Icons.sort_by_alpha),
  nameDesc('الاسم (ي - أ)', Icons.sort_by_alpha),
  qtyAsc('الأقل كمية', Icons.trending_down),
  qtyDesc('الأكثر كمية', Icons.trending_up),
  outFirst('المنتهية أولاً', Icons.remove_shopping_cart_outlined),
  priceDesc('الأعلى سعراً', Icons.arrow_upward_rounded),
  priceAsc('الأقل سعراً', Icons.arrow_downward_rounded),
  newest('الأحدث إضافةً', Icons.fiber_new_outlined),
  oldest('الأقدم', Icons.history_toggle_off_outlined);

  const _SortKey(this.label, this.icon);

  final String label;
  final IconData icon;

  /// هل هذا الفرز يتعلق بالكمية/المخزون؟
  bool get isStock =>
      this == _SortKey.qtyAsc ||
      this == _SortKey.qtyDesc ||
      this == _SortKey.outFirst;
}

/// مقارنة صنفين حسب المفتاح — كلها محلية وبلا أي شبكة.
int _compareItems(Item a, Item b, _SortKey key) {
  int byName(String x, String y) =>
      x.trim().toLowerCase().compareTo(y.trim().toLowerCase());
  return switch (key) {
    _SortKey.nameAsc => byName(a.name, b.name),
    _SortKey.nameDesc => byName(b.name, a.name),
    _SortKey.qtyAsc => a.quantity.compareTo(b.quantity),
    _SortKey.qtyDesc => b.quantity.compareTo(a.quantity),
    // المنتهية أولاً: الكمية صفر في المقدمة، ثم الأقرب لحد الطلب.
    _SortKey.outFirst => () {
        final ao = a.quantity <= 0 ? 0 : 1;
        final bo = b.quantity <= 0 ? 0 : 1;
        final c = ao.compareTo(bo);
        return c != 0 ? c : a.quantity.compareTo(b.quantity);
      }(),
    _SortKey.priceDesc => b.sellPrice.compareTo(a.sellPrice),
    _SortKey.priceAsc => a.sellPrice.compareTo(b.sellPrice),
    _SortKey.newest => b.createdAt.compareTo(a.createdAt),
    _SortKey.oldest => a.createdAt.compareTo(b.createdAt),
  };
}

/// شاشة بيانات الأصناف والفئات فقط.
///
/// تبدأ الفئات/الأقسام هنا أولًا (فئة رئيسية وفئات فرعية)، ثم تُسجَّل
/// الأصناف داخلها. لا تُسجّل هذه الشاشة شراءً أو بيعًا أو مرتجعًا أو
/// تسوية أو أي حركة مخزنية؛ فهي مخصّصة للبيانات الأساسية فقط.
class InventoryScreen extends ConsumerStatefulWidget {
  const InventoryScreen({super.key});

  @override
  ConsumerState<InventoryScreen> createState() => _InventoryScreenState();
}

class _InventoryScreenState extends ConsumerState<InventoryScreen> {
  String _mode = 'list';
  _SortKey _sort = _SortKey.nameAsc;
  int? _sectionId; // القسم المختار (null = الكل، -1 = «عام/بدون قسم»)
  int? _rootId; // الفئة الرئيسية المختارة (null = الكل)
  int? _subId; // الفئة الفرعية المختارة (null = كل ما تحت الرئيسية)
  bool _selectionMode = false;
  bool _expiryOnly = false;
  bool _showValuation = false;
  bool _catalogBusy = false;
  bool _desktopHeaderExpanded = false;
  final Set<int> _selectedItemIds = <int>{};
  StreamSubscription<int>? _syncBusSub;

  @override
  void initState() {
    super.initState();
    _loadPreferredMode();
    _syncBusSub = SyncActivityBus.instance.stream.listen((_) {
      if (!mounted) return;
      ref.invalidate(itemsProvider);
      ref.invalidate(itemCategoriesProvider);
      ref.invalidate(itemCategoryTreeProvider);
      ref.invalidate(sectionsProvider);
      ref.invalidate(inventorySummaryProvider);
      ref.invalidate(pendingItemConflictsProvider);
      setState(() {});
    });
  }

  @override
  void dispose() {
    _syncBusSub?.cancel();
    super.dispose();
  }

  /// التفضيلات المحلية لشاشة المخزون (نمط العرض + طي/إظهار تقييم المخزون).
  Future<void> _loadPreferredMode() async {
    try {
      final st = await ref.read(repoProvider).settings();
      if (!mounted) return;
      final m = (st[kInventoryViewModeKey] ?? '').trim();
      final showVal = (st[kInventoryShowValuationKey] ?? '').trim() == '1';
      setState(() {
        if (m == 'grid' || m == 'list') _mode = m;
        _showValuation = showVal;
      });
    } catch (_) {}
  }

  Future<void> _setMode(String mode) async {
    if (_mode == mode) return;
    setState(() => _mode = mode);
    try {
      await ref.read(repoProvider).setSetting(kInventoryViewModeKey, mode);
    } catch (_) {}
  }

  Future<void> _toggleValuation() async {
    final next = !_showValuation;
    setState(() => _showValuation = next);
    try {
      await ref
          .read(repoProvider)
          .setSetting(kInventoryShowValuationKey, next ? '1' : '0');
    } catch (_) {}
  }

  bool _canSeeCost() {
    final isOwner = ref.read(isOwnerProvider).valueOrNull ?? true;
    final mode = ref.read(workspaceModeProvider).valueOrNull ?? 'standalone';
    final user = ref.read(currentUserProvider).valueOrNull;
    return (mode == 'standalone' || isOwner) &&
        (user == null ||
            user.role == UserRole.admin ||
            user.role == UserRole.agent);
  }

  Future<CatalogExportFormat?> _pickCatalogFormat({
    required String title,
    required String actionLabel,
  }) =>
      showModalBottomSheet<CatalogExportFormat>(
        context: context,
        useSafeArea: true,
        showDragHandle: true,
        builder: (ctx) => Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'اختر الصيغة المناسبة لـ$actionLabel',
                style: TextStyle(
                  fontSize: 12.5,
                  color: AppColors.text2Of(ctx),
                ),
              ),
              const SizedBox(height: 12),
              ListTile(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: BorderSide(color: AppColors.borderOf(ctx)),
                ),
                leading: Icon(
                  Icons.data_object_rounded,
                  color: AppColors.primaryOf(ctx),
                ),
                title: Text(
                  ctx.tr('ملف كتالوج شامل (JSON)'),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                onTap: () => Navigator.pop(ctx, CatalogExportFormat.json),
              ),
              const SizedBox(height: 8),
              ListTile(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: BorderSide(color: AppColors.borderOf(ctx)),
                ),
                leading: Icon(
                  Icons.table_chart_outlined,
                  color: AppColors.greenOf(ctx),
                ),
                title: Text(
                  ctx.tr('جدول بيانات (CSV / Excel)'),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                onTap: () => Navigator.pop(ctx, CatalogExportFormat.csv),
              ),
              const SizedBox(height: 8),
              ListTile(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                  side: BorderSide(color: AppColors.borderOf(ctx)),
                ),
                leading: Icon(
                  Icons.picture_as_pdf_outlined,
                  color: AppColors.dangerOf(ctx),
                ),
                title: Text(
                  ctx.tr('تقرير كتالوج منسق (PDF)'),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                onTap: () => Navigator.pop(ctx, CatalogExportFormat.pdf),
              ),
            ],
          ),
        ),
      );

  Future<({String orgName, String printedBy})> _resolveCatalogMeta() async {
    final repo = ref.read(repoProvider);
    final st = await repo.settings();
    final orgName =
        (st['businessName'] ?? st['org.name'] ?? 'المتجر').trim();
    final user = ref.read(currentUserProvider).valueOrNull;
    final owner = ref.read(ownerDisplayNameProvider).valueOrNull;
    final printedBy = (user?.name ?? owner ?? st['profile.owner_name'] ?? '')
        .trim();
    return (orgName: orgName, printedBy: printedBy);
  }

  Future<void> _shareCatalog() async {
    if (_catalogBusy) return;
    final format = await _pickCatalogFormat(
      title: 'مشاركة كتالوج الأصناف',
      actionLabel: 'المشاركة عبر التطبيقات',
    );
    if (format == null || !mounted) return;
    setState(() => _catalogBusy = true);
    try {
      final meta = await _resolveCatalogMeta();
      await CatalogPortabilityService.shareCatalogFile(
        ref.read(repoProvider),
        format: format,
        includeBuyPrice: _canSeeCost(),
        orgName: meta.orgName,
        printedBy: meta.printedBy,
      );
    } catch (e) {
      if (mounted) {
        showSnack(context, 'تعذرت مشاركة الكتالوج: $e', error: true);
      }
    } finally {
      if (mounted) setState(() => _catalogBusy = false);
    }
  }

  Future<void> _saveCatalog({CatalogExportFormat? fixedFormat}) async {
    if (_catalogBusy) return;
    final format = fixedFormat ??
        await _pickCatalogFormat(
          title: 'حفظ كتالوج الأصناف في الجهاز',
          actionLabel: 'الحفظ في الجهاز',
        );
    if (format == null || !mounted) return;
    setState(() => _catalogBusy = true);
    try {
      final meta = await _resolveCatalogMeta();
      final saved = await CatalogPortabilityService.saveCatalogToDevice(
        ref.read(repoProvider),
        format: format,
        includeBuyPrice: _canSeeCost(),
        orgName: meta.orgName,
        printedBy: meta.printedBy,
      );
      if (mounted) {
        showSnack(
          context,
          'تم حفظ الكتالوج بنجاح في: ${saved.path}',
        );
      }
    } catch (e) {
      if (mounted) {
        showSnack(context, 'تعذر حفظ الكتالوج: $e', error: true);
      }
    } finally {
      if (mounted) setState(() => _catalogBusy = false);
    }
  }

  Future<void> _exportCatalog() async {
    if (_catalogBusy) return;
    final format = await _pickCatalogFormat(
      title: 'تصدير كتالوج الأصناف',
      actionLabel: 'التصدير والنسخ',
    );
    if (format == null || !mounted) return;
    setState(() => _catalogBusy = true);
    try {
      final meta = await _resolveCatalogMeta();
      final saved = await CatalogPortabilityService.saveCatalogToDevice(
        ref.read(repoProvider),
        format: format,
        includeBuyPrice: _canSeeCost(),
        orgName: meta.orgName,
        printedBy: meta.printedBy,
      );
      await CatalogPortabilityService.shareCatalogFile(
        ref.read(repoProvider),
        format: format,
        includeBuyPrice: _canSeeCost(),
        orgName: meta.orgName,
        printedBy: meta.printedBy,
      );
      if (mounted) {
        showSnack(context, 'تم تصدير الكتالوج (${saved.uri.pathSegments.last})');
      }
    } catch (e) {
      if (mounted) {
        showSnack(context, 'تعذر تصدير الكتالوج: $e', error: true);
      }
    } finally {
      if (mounted) setState(() => _catalogBusy = false);
    }
  }

  Future<void> _importCatalog() async {
    if (_catalogBusy) return;
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['json', 'csv'],
      );
      final path = picked?.files.single.path;
      if (path == null || path.isEmpty || !mounted) return;

      final content = await File(path).readAsString();
      final lower = path.toLowerCase();
      final catalog = lower.endsWith('.csv')
          ? parsePortableCatalogCsv(content)
          : parsePortableCatalogJson(content);

      if (catalog.items.isEmpty) {
        if (mounted) {
          showSnack(context, 'الملف لا يحتوي على أصناف صالحة للاستيراد',
              error: true);
        }
        return;
      }

      var updateExisting = false;
      if (!mounted) return;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setModalState) => AlertDialog(
            title: Text(ctx.tr('تأكيد استيراد الكتالوج')),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'تم العثور على:\n'
                  '• ${catalog.items.length} صنف\n'
                  '• ${catalog.categories.length} فئة\n'
                  '• ${catalog.sections.length} قسم',
                ),
                const SizedBox(height: 12),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  value: updateExisting,
                  onChanged: (v) =>
                      setModalState(() => updateExisting = v ?? false),
                  title: Text(
                    ctx.tr('تحديث الأصناف الموجودة بنفس الباركود أو الاسم'),
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(ctx.tr('إلغاء')),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(ctx.tr('استيراد الآن')),
              ),
            ],
          ),
        ),
      );
      if (confirmed != true || !mounted) return;

      setState(() => _catalogBusy = true);
      final res = await CatalogPortabilityService.importCatalog(
        ref.read(repoProvider),
        catalog,
        updateExistingBySku: updateExisting,
      );
      bump(ref);
      if (mounted) {
        showSnack(
          context,
          'تم استيراد ${res.addedItems} صنف، تحديث ${res.updatedItems}، وتجاوز ${res.skippedDuplicates} مكرر',
        );
      }
    } catch (e) {
      if (mounted) {
        showSnack(
          context,
          'تعذر استيراد الكتالوج: ${'$e'.replaceFirst('Bad state: ', '')}',
          error: true,
        );
      }
    } finally {
      if (mounted) setState(() => _catalogBusy = false);
    }
  }

  Future<void> _restoreCatalogFromBackup() async {
    if (_catalogBusy) return;
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.any,
      );
      final path = picked?.files.single.path;
      if (path == null || path.isEmpty || !mounted) return;

      final ok = await confirmDialog(
        context,
        title: 'استرجاع كتالوج الأصناف من نسخة احتياطية',
        message: 'سيتم استرجاع الأقسام والفئات والأصناف المفقودة أو المحذوفة من ملف '
            'النسخة المختارة بعد أخذ لقطة أمان تلقائية، مع الحفاظ التام على الفواتير والقيود الحالية.',
        confirmText: 'استرجاع الكتالوج',
      );
      if (ok != true || !mounted) return;

      setState(() => _catalogBusy = true);
      SyncEngine? engine;
      SubscriptionState? subscription;
      try {
        engine = ref.read(syncEngineProvider);
      } catch (_) {}
      try {
        subscription = ref.read(subscriptionProvider).valueOrNull;
      } catch (_) {}

      final res = await CatalogRecoveryService.restoreCatalogFromBackup(
        ref.read(repoProvider),
        File(path),
        engine: engine,
        sub: subscription,
      );
      bump(ref);
      if (mounted) {
        showSnack(
          context,
          'تم استرجاع ${res.restoredItems} صنف و${res.restoredCategories} فئة و${res.restoredSections} قسم بنجاح',
        );
      }
    } catch (e) {
      if (mounted) {
        showSnack(
          context,
          'تعذر استرجاع الكتالوج: ${'$e'.replaceFirst('Bad state: ', '')}',
          error: true,
        );
      }
    } finally {
      if (mounted) setState(() => _catalogBusy = false);
    }
  }

  void _selectSection(int? id) => setState(() {
        _sectionId = id;
        _rootId = null;
        _subId = null;
      });

  void _selectRoot(int? id) => setState(() {
        _rootId = id;
        _subId = null;
      });

  void _selectSub(int? id) => setState(() => _subId = id);

  void _selectRootAndSub(int? rootId, int? subId) => setState(() {
        _rootId = rootId;
        _subId = subId;
      });

  void _toggleItemSelection(int? itemId) {
    if (itemId == null) return;
    setState(() {
      if (!_selectedItemIds.remove(itemId)) {
        _selectedItemIds.add(itemId);
      }
      if (_selectedItemIds.isEmpty) {
        _selectionMode = false;
      }
    });
  }

  /// معرّفات الفئات المطلوب عرضها شجرياً لأي عمق (null = كل الأصناف).
  Set<int>? _selectedIds(List<ItemCategory> roots) {
    if (_subId != null) {
      return getCategoryAndAllDescendantIds(_subId!, roots);
    }
    if (_rootId != null) {
      return getCategoryAndAllDescendantIds(_rootId!, roots);
    }
    // قسم محدد بلا فئة: كل أصناف فئاته وأحفادها (أو الفئات بلا قسم في «عام»).
    if (_sectionId != null) {
      final ids = <int>{};
      for (final c in _rootsOfSection(roots)) {
        if (c.id != null) {
          ids.addAll(getCategoryAndAllDescendantIds(c.id!, roots));
        }
      }
      return ids;
    }
    return null;
  }

  /// فئات القسم المختار: قسم محدد ⇒ فئاته؛ «عام» ⇒ الفئات بلا قسم؛
  /// «الكل» ⇒ كل الفئات الرئيسية.
  List<ItemCategory> _rootsOfSection(List<ItemCategory> roots) {
    if (_sectionId == null) return roots;
    if (_sectionId == kGeneralSectionId) {
      return roots.where((c) => c.sectionId == null).toList();
    }
    return roots.where((c) => c.sectionId == _sectionId).toList();
  }

  Map<int, int> _buildCategorySectionMap(List<ItemCategory> roots) {
    final map = <int, int>{};
    void visit(ItemCategory node, int? inheritedSecId) {
      final effSec = node.sectionId ?? inheritedSecId;
      if (node.id != null && effSec != null) {
        map[node.id!] = effSec;
      }
      for (final ch in node.children) {
        visit(ch, effSec);
      }
    }

    for (final r in roots) {
      visit(r, r.sectionId);
    }
    return map;
  }

  List<Item> _visibleItems(
    List<ItemCategory> roots,
    List<Item> items, {
    List<Section> sections = const <Section>[],
    bool isRestaurant = false,
  }) {
    final activeSort =
        isRestaurant && _sort.isStock ? _SortKey.nameAsc : _sort;
    if (isRestaurant) {
      final activeSecIds = sections.map((s) => s.id).whereType<int>().toSet();
      final catSecMap = _buildCategorySectionMap(roots);
      final q = ref.read(itemQueryProvider).trim();
      final out = items.where((it) {
        if (it.isDeleted) return false;
        if (_sectionId != null) {
          final rawSec = it.sectionId ??
              (it.categoryId != null ? catSecMap[it.categoryId!] : null);
          final effSec =
              (rawSec != null && activeSecIds.contains(rawSec)) ? rawSec : null;
          if (_sectionId == kGeneralSectionId) {
            if (effSec != null) return false;
          } else if (effSec != _sectionId) {
            return false;
          }
        }
        if (q.isEmpty) return true;
        return _tierOf(it, q) > ItemSearchTier.none;
      }).toList();
      if (q.isEmpty) {
        out.sort((a, b) => _compareItems(a, b, activeSort));
        return out;
      }
      final tiered = <MapEntry<int, Item>>[
        for (final it in out) MapEntry(_tierOf(it, q), it),
      ]..sort((a, b) {
          final byTier = b.key.compareTo(a.key);
          return byTier != 0
              ? byTier
              : _compareItems(a.value, b.value, activeSort);
        });
      return [for (final e in tiered) e.value];
    }

    final ids = _selectedIds(roots);
    final q = ref.read(itemQueryProvider).trim();
    final out = items.where((it) {
      // استثناء صريح للأصناف المحذوفة
      if (it.isDeleted) return false;
      if (_expiryOnly && (!it.hasExpiry || (!it.isExpired && !it.isExpiringSoon()))) {
        return false;
      }
      if (ids != null) {
        if (_sectionId == kGeneralSectionId && _rootId == null) {
          final isUncategorized = it.categoryId == null || it.categoryId == 0;
          final isGeneralSection = it.sectionId == null || it.sectionId == 0;
          final inGeneralCat =
              it.categoryId != null && ids.contains(it.categoryId);
          if (!isUncategorized && !isGeneralSection && !inGeneralCat) {
            return false;
          }
        } else if (_sectionId != null && _rootId == null) {
          final inSec = it.sectionId == _sectionId;
          final inSecCat =
              it.categoryId != null && ids.contains(it.categoryId);
          if (!inSec && !inSecCat) return false;
        } else if (it.categoryId == null || !ids.contains(it.categoryId)) {
          return false;
        }
      }
      if (q.isEmpty) return true;
      // (3.98.39 / الملاحظة 4) الملاحظات تُبحث لكن بدرجة أدنى: تظهر نتائج
      // الدرجة الأولى أولاً ثم نتائج الملاحظات وحدها.
      return _tierOf(it, q) > ItemSearchTier.none;
    }).toList();
    if (q.isEmpty) {
      out.sort((a, b) => _compareItems(a, b, activeSort));
      return out;
    }
    // ترتيب مستقر يحافظ على الفرز المختار داخل كل درجة.
    final tiered = <MapEntry<int, Item>>[
      for (final it in out) MapEntry(_tierOf(it, q), it),
    ]..sort((a, b) {
        final byTier = b.key.compareTo(a.key);
        return byTier != 0 ? byTier : _compareItems(a.value, b.value, activeSort);
      });
    return [for (final e in tiered) e.value];
  }

  /// درجة مطابقة الصنف للبحث (الملاحظة 4) — تُستخدم للتصفية والترتيب معاً.
  int _tierOf(Item it, String query) => itemSearchTier(
        query: query,
        name: it.name,
        sku: it.sku,
        category: it.category,
        notes: it.notes,
        plu: it.plu,
        id: it.id,
      );

  /// شارة التصنيف: «اسم القسم • الفئة الرئيسية › الفئة الفرعية › ...».
  String _badgeOf(
    Item item,
    List<ItemCategory> roots,
    List<Section> sections, {
    bool isRestaurant = false,
  }) {
    String catName = item.category.trim();
    int? sectionId;
    final cid = item.categoryId;
    if (cid != null) {
      final path = getCategoryPath(cid, roots);
      if (path.isNotEmpty) {
        catName = path.map((c) => c.name).join(' › ');
        for (var i = path.length - 1; i >= 0; i--) {
          if (path[i].sectionId != null) {
            sectionId = path[i].sectionId;
            break;
          }
        }
      }
    }
    sectionId ??= item.sectionId;
    String? secName;
    for (final sec in sections) {
      if (sec.id == sectionId) {
        secName = sec.name;
        break;
      }
    }
    if (isRestaurant) {
      return (secName != null && secName.isNotEmpty) ? secName : 'عام';
    }
    if (secName != null && secName.isNotEmpty) {
      return catName.isEmpty ? secName : '$secName • $catName';
    }
    if (catName.isNotEmpty) return catName;
    return 'بدون قسم';
  }

  String _findCategoryName(List<ItemCategory> roots, int? id) {
    if (id == null) return 'فئة';
    final path = getCategoryPath(id, roots);
    if (path.isNotEmpty) {
      return path.map((c) => c.name).join(' › ');
    }
    return findCategoryInTree(id, roots)?.name ?? 'فئة';
  }

  String _findSectionName(List<Section> sections, int? id) {
    if (id == null) return 'قسم';
    if (id == kGeneralSectionId) return 'عام';
    for (final s in sections) {
      if (s.id == id) return s.name;
    }
    return 'قسم';
  }

  @override
  Widget build(BuildContext context) {
    final categoriesAsync = ref.watch(itemCategoryTreeProvider);
    final itemSearchQ = ref.watch(itemQueryProvider).trim();
    final allCatalogAsync = ref.watch(itemsProvider);
    final itemsAsync =
        itemSearchQ.isEmpty ? allCatalogAsync : ref.watch(inventoryItemsProvider);
    final sectionsAsync = ref.watch(sectionsProvider);
    final openShortagesRequest = ref.watch(inventoryShortagesModeProvider);
    final sections = sectionsAsync.valueOrNull ?? const <Section>[];
    final allItems = allCatalogAsync.valueOrNull ??
        itemsAsync.valueOrNull ??
        const <Item>[];
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final shortagesCount =
        isRestaurant ? 0 : allItems.where(isShortageItem).length;

    if (openShortagesRequest && !isRestaurant) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ref.read(inventoryShortagesModeProvider.notifier).state = false;
        openShortagesListSheet(context, ref);
      });
    } else if (openShortagesRequest && isRestaurant) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ref.read(inventoryShortagesModeProvider.notifier).state = false;
      });
    }

    final isOwner = ref.watch(isOwnerProvider).valueOrNull ?? true;
    final workspaceMode =
        ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final canManageCatalog = workspaceMode == 'standalone' || isOwner;
    final currentRoots = categoriesAsync.valueOrNull ?? const <ItemCategory>[];
    final isDesktop = isDesktopLayout(context);

    return Stack(
      children: [
        Column(
          children: [
            if (isDesktop)
              _DesktopInventoryToolbar(
                mode: _mode,
                sort: isRestaurant && _sort.isStock ? _SortKey.nameAsc : _sort,
                totalCount: allItems.length,
                shortagesCount: shortagesCount,
                canManageCatalog: canManageCatalog,
                isRestaurant: isRestaurant,
                expanded: _desktopHeaderExpanded,
                activeFilterCount: (_sectionId != null ? 1 : 0) +
                    (_rootId != null ? 1 : 0) +
                    (_subId != null ? 1 : 0),
                onToggleExpanded: () => setState(
                  () => _desktopHeaderExpanded = !_desktopHeaderExpanded,
                ),
                onAddItem: () => openItemForm(
                  context,
                  ref,
                  categoryId: isRestaurant ? null : (_subId ?? _rootId),
                  sectionId: _sectionId,
                ),
                onModeChanged: _setMode,
                onSortChanged: (k) => setState(() => _sort = k),
                onOpenShortages: () => openShortagesListSheet(context, ref),
                onShareCatalog: _shareCatalog,
                onSaveCatalog: () => _saveCatalog(),
                onExportCatalog: _exportCatalog,
                onImportCatalog: canManageCatalog ? _importCatalog : null,
                onRestoreCatalog:
                    canManageCatalog ? _restoreCatalogFromBackup : null,
                onManageHierarchy: () => openCategoryManager(
                  context,
                  ref,
                  currentRoots,
                  sections,
                ),
              )
            else
              _InventoryToolbar(
                mode: _mode,
                sort: isRestaurant && _sort.isStock ? _SortKey.nameAsc : _sort,
                shortagesCount: shortagesCount,
                canManageCatalog: canManageCatalog,
                isRestaurant: isRestaurant,
                onModeChanged: _setMode,
                onSortChanged: (k) => setState(() => _sort = k),
                onOpenShortages: () => openShortagesListSheet(context, ref),
                onShareCatalog: _shareCatalog,
                onSaveCatalog: () => _saveCatalog(),
                onExportCatalog: _exportCatalog,
                onImportCatalog: canManageCatalog ? _importCatalog : null,
                onRestoreCatalog:
                    canManageCatalog ? _restoreCatalogFromBackup : null,
                onManageHierarchy: () => openCategoryManager(
                  context,
                  ref,
                  currentRoots,
                  sections,
                ),
              ),
            if (!isDesktop || _desktopHeaderExpanded)
              categoriesAsync.when(
                skipLoadingOnReload: true,
                skipLoadingOnRefresh: true,
                loading: () => const SizedBox(height: 54),
                error: (_, __) => const SizedBox.shrink(),
                data: (roots) => _HierarchyFilterBar(
                sections: sections,
                roots: roots,
                sectionId: _sectionId,
                rootId: isRestaurant ? null : _rootId,
                subId: isRestaurant ? null : _subId,
                isRestaurant: isRestaurant,
                onSection: _selectSection,
                onRoot: _selectRoot,
                onSub: _selectSub,
                onRootAndSub: _selectRootAndSub,
                onAddCategory: (sectionId) => openItemCategoryForm(
                  context,
                  ref,
                  parentId: null,
                  sectionId: sectionId,
                ),
                onAddSubcategory: (parentId, sectionId) => openItemCategoryForm(
                  context,
                  ref,
                  parentId: parentId,
                  sectionId: sectionId,
                ),
                onAddSection: () => openSectionForm(context, ref),
                onManage: () =>
                    openCategoryManager(context, ref, roots, sections),
              ),
            ),
            if (!isDesktop || _desktopHeaderExpanded)
            const FirstVisitTip(
              tipId: 'inventory',
              message: 'رتّب أصنافك داخل فئات واضحة لتظهر فوراً في نقطة البيع والجرد.',
            ),
            const ItemConflictBanner(),
            Expanded(
              child: categoriesAsync.when(
                skipLoadingOnReload: true,
                skipLoadingOnRefresh: true,
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (e, _) => EmptyState(
                  icon: Icons.error_outline,
                  title: 'تعذّر تحميل الفئات',
                  message: '$e',
                ),
                data: (roots) => itemsAsync.when(
                  skipLoadingOnReload: true,
                  skipLoadingOnRefresh: true,
                  loading: () =>
                      const Center(child: CircularProgressIndicator()),
                  error: (e, _) => EmptyState(
                    icon: Icons.error_outline,
                    title: 'تعذّر تحميل المنتجات',
                    message: '$e',
                  ),
                  data: (items) =>
                      _buildBody(context, roots, items, sections, isRestaurant),
                ),
              ),
            ),
          ],
        ),
        if (!isDesktop)
          Positioned(
            left: 16,
            bottom: 16,
            child: FloatingActionButton(
              heroTag: 'inventory_add_item_fab',
              tooltip: context.tr('إضافة صنف جديد'),
              onPressed: () => openItemForm(
                context,
                ref,
                categoryId: isRestaurant ? null : (_subId ?? _rootId),
                sectionId: _sectionId,
              ),
              child: const Icon(Icons.add_rounded, size: 28),
            ),
          ),
      ],
    );
  }

  Widget _buildBody(
    BuildContext context,
    List<ItemCategory> roots,
    List<Item> items,
    List<Section> sections,
    bool isRestaurant,
  ) {
    if (isRestaurant && sections.isEmpty && items.isEmpty) {
      return EmptyState(
        icon: Icons.storefront_outlined,
        title: 'ابدأ بإضافة قسم',
        message: 'أنشئ أقسام قائمة المطعم والكافيه، ثم أضف كل صنف داخل قسمه.',
        action: FilledButton.icon(
          onPressed: () => openSectionForm(context, ref),
          icon: const Icon(Icons.add),
          label: Text(context.tr('إضافة أول قسم')),
        ),
      );
    }
    if (isRestaurant && items.isEmpty) {
      return EmptyState(
        icon: Icons.restaurant_menu_rounded,
        title: 'أضف أول صنف',
        message: 'أضف الأصناف والأسعار داخل الأقسام لتظهر مباشرة في شاشة البيع.',
        action: FilledButton.icon(
          onPressed: () => openItemForm(
            context,
            ref,
            sectionId: _sectionId,
          ),
          icon: const Icon(Icons.add),
          label: Text(context.tr('إضافة صنف جديد')),
        ),
      );
    }
    if (!isRestaurant && roots.isEmpty && items.isEmpty) {
      return EmptyState(
        icon: Icons.create_new_folder_outlined,
        title: 'ابدأ بإضافة فئة',
        message: 'ابدأ بفئة بسيطة مثل «مشروبات» أو «أدوات»، ثم أضف أصنافك داخلها بسهولة.',
        action: FilledButton.icon(
          onPressed: () => openItemCategoryForm(context, ref),
          icon: const Icon(Icons.add),
          label: Text(context.tr('إضافة أول فئة')),
        ),
      );
    }
    final visible = _visibleItems(
      roots,
      items,
      sections: sections,
      isRestaurant: isRestaurant,
    );
    if (visible.isEmpty) {
      return EmptyState(
        icon: Icons.search_off,
        title: 'لا توجد نتائج',
        message: isRestaurant
            ? 'جرّب كلمة بحث أخرى أو بدّل القسم.'
            : 'جرّب كلمة بحث أخرى أو بدّل الفئة.',
        action: FilledButton.tonalIcon(
          onPressed: () {
            ref.read(itemQueryProvider.notifier).state = '';
            setState(() {
              _rootId = null;
              _subId = null;
              _sectionId = null;
              _expiryOnly = false;
            });
          },
          icon: const Icon(Icons.filter_alt_off_outlined, size: 18),
          label: Text(context.tr('مسح الفلاتر')),
        ),
      );
    }
    const pad = EdgeInsets.fromLTRB(12, 4, 12, 96);
    // عدد الأعمدة حسب العرض: هاتف 3 (طلب 3.98.34) · لوحي 4 · حاسوب 5.
    final w = MediaQuery.sizeOf(context).width;
    final cols = w >= 900 ? 5 : (w >= 600 ? 4 : 3);
    final isDesktop = isDesktopLayout(context);
    final isOwnerVal = ref.watch(isOwnerProvider).valueOrNull ?? true;
    final workspaceModeVal =
        ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final currentUserVal = ref.watch(currentUserProvider).valueOrNull;
    final deviceRoleVal = ref.watch(deviceRoleProvider).valueOrNull?.role;
    final canEditItems = !isRestrictedWorkspaceMember(
      workspaceMode: workspaceModeVal,
      isOwner: isOwnerVal,
      user: currentUserVal,
      deviceRole: deviceRoleVal,
    );
    final canSeeCostCol = !isRestaurant &&
        (workspaceModeVal == 'standalone' || isOwnerVal) &&
        (currentUserVal == null ||
            currentUserVal.role == UserRole.admin ||
            currentUserVal.role == UserRole.agent);

    final child = _mode == 'grid'
        ? GridView.builder(
            padding: isDesktop ? const EdgeInsets.fromLTRB(4, 6, 4, 24) : pad,
            itemCount: visible.length,
            gridDelegate: isDesktop
                ? SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: cols,
                    mainAxisSpacing: 10,
                    crossAxisSpacing: 10,
                    mainAxisExtent: isRestaurant ? 148 : 226,
                  )
                : SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: cols,
                    mainAxisSpacing: 8,
                    crossAxisSpacing: 8,
                    childAspectRatio: isRestaurant
                        ? (cols >= 4 ? 1.05 : .95)
                        : (cols >= 4 ? .82 : .70),
                  ),
            itemBuilder: (_, i) {
              final it = visible[i];
              return _ItemGridCard(
                item: it,
                badge: _badgeOf(
                  it,
                  roots,
                  sections,
                  isRestaurant: isRestaurant,
                ),
                selectionMode: _selectionMode,
                selected: it.id != null && _selectedItemIds.contains(it.id),
                onToggleSelect: () => _toggleItemSelection(it.id),
                onStartSelect: () {
                  if (it.id == null) return;
                  setState(() {
                    _selectionMode = true;
                    _selectedItemIds.add(it.id!);
                  });
                },
              );
            },
          )
        : (isDesktop
            ? _DesktopInventoryTable(
                items: visible,
                roots: roots,
                sections: sections,
                isRestaurant: isRestaurant,
                canEditItems: canEditItems,
                canSeeCost: canSeeCostCol,
                selectionMode: _selectionMode,
                selectedItemIds: _selectedItemIds,
                badgeOf: (it) => _badgeOf(
                  it,
                  roots,
                  sections,
                  isRestaurant: isRestaurant,
                ),
                onToggleSelect: _toggleItemSelection,
                onRefresh: () => bump(ref),
              )
            : ListView.builder(
                padding: pad,
                itemCount: visible.length,
                itemBuilder: (_, i) {
                  final it = visible[i];
                  return _ItemTile(
                    item: it,
                    badge: _badgeOf(
                      it,
                      roots,
                      sections,
                      isRestaurant: isRestaurant,
                    ),
                    selectionMode: _selectionMode,
                    selected: it.id != null && _selectedItemIds.contains(it.id),
                    onToggleSelect: () => _toggleItemSelection(it.id),
                  );
                },
              ));
    final isOwner = ref.watch(isOwnerProvider).valueOrNull ?? true;
    final workspaceMode =
        ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final currentUser = ref.watch(currentUserProvider).valueOrNull;
    final deviceRole = ref.watch(deviceRoleProvider).valueOrNull?.role;
    final restrictedMember = isRestrictedWorkspaceMember(
      workspaceMode: workspaceMode,
      isOwner: isOwner,
      user: currentUser,
      deviceRole: deviceRole,
    );
    final canSeeValuation =
        !isRestaurant &&
        (workspaceMode == 'standalone' || isOwner) &&
        (currentUser == null ||
            currentUser.role == UserRole.admin ||
            currentUser.role == UserRole.agent);

    var totalCostValue = 0.0;
    var totalSellingValue = 0.0;
    if (canSeeValuation) {
      for (final it in visible) {
        if (it.quantity > 0) {
          totalCostValue += it.quantity * it.buyPrice;
          totalSellingValue += it.quantity * it.sellPrice;
        }
      }
    }

    return RefreshIndicator(
      onRefresh: () async => bump(ref),
      child: Column(
        children: [
          if (canSeeValuation)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 6, 14, 2),
              child: Container(
                decoration: BoxDecoration(
                  color: AppColors.surfaceOf(context),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: AppColors.borderOf(context)),
                ),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    InkWell(
                      onTap: _toggleValuation,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.analytics_outlined,
                              size: 16,
                              color: AppColors.infoOf(context),
                            ),
                            const SizedBox(width: 6),
                            Text(
                              'تقييم المخزون',
                              style: TextStyle(
                                fontSize: 12.5,
                                fontWeight: FontWeight.w800,
                                color: AppColors.textOf(context),
                              ),
                            ),
                            if (!_showValuation) ...[
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'اضغط لعرض التكلفة وقيمة البيع',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: AppColors.text3Of(context),
                                  ),
                                ),
                              ),
                            ] else
                              const Spacer(),
                            AnimatedRotation(
                              turns: _showValuation ? 0.5 : 0.0,
                              duration: const Duration(milliseconds: 200),
                              child: Icon(
                                Icons.keyboard_arrow_down_rounded,
                                size: 20,
                                color: AppColors.text2Of(context),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    AnimatedSize(
                      duration: const Duration(milliseconds: 220),
                      curve: Curves.easeOutCubic,
                      child: !_showValuation
                          ? const SizedBox.shrink()
                          : Container(
                              padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
                              decoration: BoxDecoration(
                                border: Border(
                                  top: BorderSide(
                                    color: AppColors.borderOf(context),
                                  ),
                                ),
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          'إجمالي تكلفة المخزون (رأس المال)',
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w700,
                                            color: AppColors.text3Of(context),
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          Fmt.money(totalCostValue, 0),
                                          style: TextStyle(
                                            fontSize: 14.5,
                                            fontWeight: FontWeight.w900,
                                            color: AppColors.infoOf(context),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  Container(
                                    width: 1,
                                    height: 30,
                                    color: AppColors.borderOf(context),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          'قيمة المخزون بسعر البيع',
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w700,
                                            color: AppColors.text3Of(context),
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          Fmt.money(totalSellingValue, 0),
                                          style: TextStyle(
                                            fontSize: 14.5,
                                            fontWeight: FontWeight.w900,
                                            color: AppColors.greenOf(context),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                    ),
                  ],
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 2),
            child: _selectionMode
                ? Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 5,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.primarySoftOf(context),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: AppColors.primaryOf(context).withValues(alpha: 0.35),
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          Icons.check_circle_rounded,
                          size: 18,
                          color: AppColors.primaryOf(context),
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            'المحدد: ${_selectedItemIds.length}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w800,
                              color: AppColors.primaryOf(context),
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            minimumSize: Size.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 4,
                            ),
                          ),
                          onPressed: () {
                            final allVisibleIds = visible
                                .map((e) => e.id)
                                .whereType<int>()
                                .toSet();
                            setState(() {
                              if (_selectedItemIds.containsAll(allVisibleIds)) {
                                _selectedItemIds.clear();
                              } else {
                                _selectedItemIds.addAll(allVisibleIds);
                              }
                            });
                          },
                          child: Text(
                            context.tr('الكل'),
                            style: const TextStyle(fontSize: 11.5),
                          ),
                        ),
                        const Spacer(),
                        FilledButton.icon(
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            minimumSize: Size.zero,
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                          ),
                          onPressed: _selectedItemIds.isEmpty
                              ? null
                              : () async {
                                  final selectedItems = items
                                      .where((e) =>
                                          e.id != null &&
                                          _selectedItemIds.contains(e.id))
                                      .toList();
                                  final moved = await openMoveItemsSheet(
                                    context,
                                    ref,
                                    itemsToMove: selectedItems,
                                  );
                                  if (moved == true && mounted) {
                                    setState(() {
                                      _selectedItemIds.clear();
                                      _selectionMode = false;
                                    });
                                  }
                                },
                          icon: const Icon(
                            Icons.drive_file_move_outlined,
                            size: 15,
                          ),
                          label: Text(
                            context.tr('نقل'),
                            style: const TextStyle(fontSize: 11.5),
                          ),
                        ),
                        const SizedBox(width: 2),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.all(4),
                          constraints: const BoxConstraints(
                            minWidth: 28,
                            minHeight: 28,
                          ),
                          tooltip: context.tr('إلغاء التحديد'),
                          icon: const Icon(Icons.close, size: 17),
                          onPressed: () => setState(() {
                            _selectedItemIds.clear();
                            _selectionMode = false;
                          }),
                        ),
                      ],
                    ),
                  )
                : Row(
                    children: [
                      Flexible(
                        child: Text(
                          '${visible.length} من ${items.length} صنف',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w700,
                            color: AppColors.text2Of(context),
                          ),
                        ),
                      ),
                      if (!restrictedMember) ...[
                        const SizedBox(width: 6),
                        InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () => setState(() => _selectionMode = true),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.drive_file_move_outlined,
                                size: 15,
                                color: AppColors.primaryOf(context),
                              ),
                              const SizedBox(width: 3),
                              Text(
                                context.tr('نقل'),
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  color: AppColors.primaryOf(context),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      ],
                      if (!isRestaurant &&
                          (items.any((it) =>
                                  !it.isDeleted &&
                                  !it.archived &&
                                  it.hasExpiry &&
                                  (it.isExpired || it.isExpiringSoon())) ||
                              _expiryOnly)) ...[
                        const SizedBox(width: 4),
                        InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () => setState(() => _expiryOnly = !_expiryOnly),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: _expiryOnly
                                  ? AppColors.accentSoftOf(context)
                                  : AppColors.accentSoftOf(context)
                                      .withValues(alpha: 0.65),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: _expiryOnly
                                    ? AppColors.accentOf(context)
                                    : AppColors.accentOf(context)
                                        .withValues(alpha: 0.35),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.event_busy_outlined,
                                  size: 13,
                                  color: AppColors.accentOf(context),
                                ),
                                const SizedBox(width: 3),
                                Text(
                                  'الصلاحية (${items.where((it) => !it.isDeleted && !it.archived && it.hasExpiry && (it.isExpired || it.isExpiringSoon())).length})',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w800,
                                    color: AppColors.accentOf(context),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          isRestaurant
                              ? (_sectionId != null
                                  ? 'قسم: ${_findSectionName(sections, _sectionId)}'
                                  : '${sections.length} قسم')
                              : (_subId != null
                                  ? 'فئة فرعية: ${_findCategoryName(roots, _subId)}'
                                  : _rootId != null
                                      ? 'فئة: ${_findCategoryName(roots, _rootId)}'
                                      : _sectionId != null
                                          ? 'قسم: ${_findSectionName(sections, _sectionId)}'
                                          : '${sections.length} قسم · ${roots.length} فئة'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.end,
                          style: TextStyle(
                            fontSize: 12,
                            color: AppColors.text3Of(context),
                          ),
                        ),
                      ),
                    ],
                  ),
          ),
          Expanded(child: child),
        ],
      ),
    );
  }
}

enum _InventoryMenuAction {
  viewList,
  viewGrid,
  sort,
  shareCatalog,
  saveCatalog,
  exportCatalog,
  importCatalog,
  restoreCatalog,
  manageHierarchy,
}

/// شريط الأدوات العلوي: بحث مدمج به ماسح الباركود + نواقص + قائمة منظمة (ثلاث نقاط).
class _InventoryToolbar extends ConsumerStatefulWidget {
  final String mode;
  final _SortKey sort;
  final int shortagesCount;
  final bool canManageCatalog;
  final bool isRestaurant;
  final ValueChanged<String> onModeChanged;
  final ValueChanged<_SortKey> onSortChanged;
  final VoidCallback onOpenShortages;
  final VoidCallback onShareCatalog;
  final VoidCallback onSaveCatalog;
  final VoidCallback onExportCatalog;
  final VoidCallback? onImportCatalog;
  final VoidCallback? onRestoreCatalog;
  final VoidCallback onManageHierarchy;

  const _InventoryToolbar({
    required this.mode,
    required this.sort,
    required this.shortagesCount,
    required this.canManageCatalog,
    this.isRestaurant = false,
    required this.onModeChanged,
    required this.onSortChanged,
    required this.onOpenShortages,
    required this.onShareCatalog,
    required this.onSaveCatalog,
    required this.onExportCatalog,
    required this.onImportCatalog,
    required this.onRestoreCatalog,
    required this.onManageHierarchy,
  });

  @override
  ConsumerState<_InventoryToolbar> createState() => _InventoryToolbarState();
}

class _InventoryToolbarState extends ConsumerState<_InventoryToolbar> {
  late final TextEditingController _searchCtrl;

  @override
  void initState() {
    super.initState();
    _searchCtrl = TextEditingController(text: ref.read(itemQueryProvider));
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _scan(BuildContext context) async {
    try {
      final code = await scanBarcode(context);
      if (code == null || code.isEmpty || !context.mounted) return;
      ref.read(itemQueryProvider.notifier).state = code;
      showSnack(context, '🔎 تم مسح الرمز: $code');
    } catch (_) {}
  }

  Future<void> _openSortPicker(BuildContext context) async {
    final keys = widget.isRestaurant
        ? _SortKey.values.where((k) => !k.isStock).toList()
        : _SortKey.values;
    final picked = await showModalBottomSheet<_SortKey>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
        children: [
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            child: Text(
              'ترتيب وفرز الأصناف',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
            ),
          ),
          for (final k in keys)
            ListTile(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              leading: Icon(
                k.icon,
                color: k == widget.sort
                    ? AppColors.primaryOf(ctx)
                    : AppColors.text2Of(ctx),
              ),
              title: Text(
                k.label,
                style: TextStyle(
                  fontWeight:
                      k == widget.sort ? FontWeight.w800 : FontWeight.w600,
                ),
              ),
              trailing: k == widget.sort
                  ? Icon(Icons.check_rounded, color: AppColors.primaryOf(ctx))
                  : null,
              onTap: () => Navigator.pop(ctx, k),
            ),
        ],
      ),
    );
    if (picked != null) {
      widget.onSortChanged(picked);
    }
  }

  void _handleMenuAction(BuildContext context, _InventoryMenuAction action) {
    switch (action) {
      case _InventoryMenuAction.viewList:
        widget.onModeChanged('list');
      case _InventoryMenuAction.viewGrid:
        widget.onModeChanged('grid');
      case _InventoryMenuAction.sort:
        _openSortPicker(context);
      case _InventoryMenuAction.shareCatalog:
        widget.onShareCatalog();
      case _InventoryMenuAction.saveCatalog:
        widget.onSaveCatalog();
      case _InventoryMenuAction.exportCatalog:
        widget.onExportCatalog();
      case _InventoryMenuAction.importCatalog:
        widget.onImportCatalog?.call();
      case _InventoryMenuAction.restoreCatalog:
        widget.onRestoreCatalog?.call();
      case _InventoryMenuAction.manageHierarchy:
        widget.onManageHierarchy();
    }
  }

  @override
  Widget build(BuildContext context) {
    final q = ref.watch(itemQueryProvider);
    if (_searchCtrl.text != q) {
      _searchCtrl.value = TextEditingValue(
        text: q,
        selection: TextSelection.collapsed(offset: q.length),
      );
    }
    final shortagesCount = widget.shortagesCount;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final fieldBg = dark ? AppColors.dSurface2 : Colors.white;
    final primary = AppColors.primaryOf(context);

    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topRight,
          end: Alignment.bottomLeft,
          colors: dark
              ? const [Color(0xFF0B2A5B), Color(0xFF14407E)]
              : (widget.isRestaurant
                  ? const [kRestaurantPrimaryDark, kRestaurantPrimary]
                  : [AppColors.primary2, AppColors.primary]),
        ),
        borderRadius: const BorderRadius.vertical(
          bottom: Radius.circular(AppRadius.sheet),
        ),
        boxShadow: [
          BoxShadow(
            color: primary.withValues(alpha: .26),
            blurRadius: 18,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
          child: Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 46,
                  child: TextField(
                    controller: _searchCtrl,
                    style: TextStyle(
                      fontSize: 14,
                      color: AppColors.textOf(context),
                    ),
                    textAlignVertical: TextAlignVertical.center,
                    decoration: InputDecoration(
                      filled: true,
                      fillColor: fieldBg,
                      hintText: widget.isRestaurant
                          ? 'ابحث باسم الصنف أو الرقم'
                          : 'ابحث بالاسم أو الباركود أو الفئة',
                      hintStyle: TextStyle(
                        color: AppColors.text3Of(context),
                        fontSize: 13,
                      ),
                      contentPadding:
                          const EdgeInsets.symmetric(horizontal: 12),
                      prefixIcon: Icon(
                        Icons.search_rounded,
                        size: 20,
                        color: AppColors.text3Of(context),
                      ),
                      prefixIconConstraints:
                          const BoxConstraints(minWidth: 38, minHeight: 38),
                      border: _pill(Colors.transparent),
                      enabledBorder: _pill(Colors.transparent),
                      focusedBorder: _pill(Colors.transparent),
                      suffixIconConstraints:
                          const BoxConstraints(minWidth: 42, minHeight: 42),
                      suffixIcon: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (q.isNotEmpty)
                            IconButton(
                              tooltip: context.tr('مسح البحث'),
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 30,
                                minHeight: 36,
                              ),
                              icon: Icon(
                                Icons.clear,
                                size: 17,
                                color: AppColors.text3Of(context),
                              ),
                              onPressed: () =>
                                  ref.read(itemQueryProvider.notifier).state = '',
                            ),
                          if (!widget.isRestaurant)
                            IconButton(
                              tooltip: context.tr('مسح الباركود'),
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsetsDirectional.only(
                                end: 6,
                                start: 2,
                              ),
                              constraints: const BoxConstraints(
                                minWidth: 36,
                                minHeight: 36,
                              ),
                              icon: Icon(
                                Icons.qr_code_scanner_rounded,
                                size: 20,
                                color: primary,
                              ),
                              onPressed: () => _scan(context),
                            ),
                        ],
                      ),
                    ),
                    onChanged: (v) =>
                        ref.read(itemQueryProvider.notifier).state = v,
                  ),
                ),
              ),
              if (!widget.isRestaurant) ...[
                const SizedBox(width: 8),
                // أيقونة النواقص مع شارة العدد
                SizedBox(
                  width: 44,
                  height: 44,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Positioned.fill(
                        child: Material(
                          color: shortagesCount > 0
                              ? const Color(0xFFF59E0B).withValues(alpha: 0.28)
                              : Colors.white.withValues(alpha: .18),
                          shape: const CircleBorder(),
                          clipBehavior: Clip.antiAlias,
                          child: IconButton(
                            tooltip: context.tr('قائمة النواقص ($shortagesCount)', 'Shortage List ($shortagesCount)'),
                            onPressed: widget.onOpenShortages,
                            icon: const Icon(
                              Icons.assignment_late_outlined,
                              color: Colors.white,
                              size: 20,
                            ),
                          ),
                        ),
                      ),
                      if (shortagesCount > 0)
                        PositionedDirectional(
                          top: -2,
                          start: -2,
                          child: IgnorePointer(
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 5,
                                vertical: 1.5,
                              ),
                              decoration: BoxDecoration(
                                color: const Color(0xFFEF4444),
                                borderRadius: BorderRadius.circular(99),
                                border: Border.all(
                                  color: Colors.white,
                                  width: 1.5,
                                ),
                              ),
                              child: Text(
                                '$shortagesCount',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 10,
                                  fontWeight: FontWeight.w900,
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
              const SizedBox(width: 6),
              // قائمة الثلاث نقاط المنظمة: العرض + الفرز + خيارات الكتالوج
              SizedBox(
                width: 44,
                height: 44,
                child: Material(
                  color: Colors.white.withValues(alpha: .18),
                  shape: const CircleBorder(),
                  clipBehavior: Clip.antiAlias,
                  child: PopupMenuButton<_InventoryMenuAction>(
                    tooltip: context.tr('المزيد من الخيارات'),
                    onSelected: (action) => _handleMenuAction(context, action),
                    icon: const Icon(
                      Icons.more_vert_rounded,
                      color: Colors.white,
                      size: 22,
                    ),
                    itemBuilder: (ctx) => [
                      PopupMenuItem<_InventoryMenuAction>(
                        value: _InventoryMenuAction.viewList,
                        child: Row(
                          children: [
                            Icon(
                              Icons.view_list_rounded,
                              size: 19,
                              color: widget.mode == 'list'
                                  ? AppColors.primaryOf(ctx)
                                  : AppColors.text2Of(ctx),
                            ),
                            const SizedBox(width: 10),
                            Expanded(child: Text(ctx.tr('عرض قائمة'))),
                            if (widget.mode == 'list')
                              Icon(
                                Icons.check_rounded,
                                size: 18,
                                color: AppColors.primaryOf(ctx),
                              ),
                          ],
                        ),
                      ),
                      PopupMenuItem<_InventoryMenuAction>(
                        value: _InventoryMenuAction.viewGrid,
                        child: Row(
                          children: [
                            Icon(
                              Icons.grid_view_rounded,
                              size: 19,
                              color: widget.mode == 'grid'
                                  ? AppColors.primaryOf(ctx)
                                  : AppColors.text2Of(ctx),
                            ),
                            const SizedBox(width: 10),
                            Expanded(child: Text(ctx.tr('عرض شبكة'))),
                            if (widget.mode == 'grid')
                              Icon(
                                Icons.check_rounded,
                                size: 18,
                                color: AppColors.primaryOf(ctx),
                              ),
                          ],
                        ),
                      ),
                      PopupMenuItem<_InventoryMenuAction>(
                        value: _InventoryMenuAction.sort,
                        child: Row(
                          children: [
                            Icon(
                              Icons.swap_vert_rounded,
                              size: 19,
                              color: AppColors.primaryOf(ctx),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text('فرز: ${widget.sort.label}'),
                            ),
                          ],
                        ),
                      ),
                      const PopupMenuDivider(),
                      PopupMenuItem<_InventoryMenuAction>(
                        value: _InventoryMenuAction.shareCatalog,
                        child: Row(
                          children: [
                            Icon(
                              Icons.share_outlined,
                              size: 19,
                              color: AppColors.infoOf(ctx),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                ctx.tr('مشاركة الكتالوج'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                      PopupMenuItem<_InventoryMenuAction>(
                        value: _InventoryMenuAction.saveCatalog,
                        child: Row(
                          children: [
                            Icon(
                              Icons.save_alt_rounded,
                              size: 19,
                              color: AppColors.greenOf(ctx),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                ctx.tr('حفظ الكتالوج'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                      PopupMenuItem<_InventoryMenuAction>(
                        value: _InventoryMenuAction.exportCatalog,
                        child: Row(
                          children: [
                            Icon(
                              Icons.file_download_outlined,
                              size: 19,
                              color: AppColors.primaryOf(ctx),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                ctx.tr('تصدير الكتالوج'),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (widget.canManageCatalog &&
                          widget.onImportCatalog != null)
                        PopupMenuItem<_InventoryMenuAction>(
                          value: _InventoryMenuAction.importCatalog,
                          child: Row(
                            children: [
                              Icon(
                                Icons.file_upload_outlined,
                                size: 19,
                                color: AppColors.accentOf(ctx),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  ctx.tr('استيراد كتالوج'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                        ),
                      if (widget.canManageCatalog &&
                          widget.onRestoreCatalog != null)
                        PopupMenuItem<_InventoryMenuAction>(
                          value: _InventoryMenuAction.restoreCatalog,
                          child: Row(
                            children: [
                              Icon(
                                Icons.restore_page_outlined,
                                size: 19,
                                color: AppColors.primaryOf(ctx),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  ctx.tr('استرجاع كتالوج الأصناف'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ],
                          ),
                        ),
                      const PopupMenuDivider(),
                      PopupMenuItem<_InventoryMenuAction>(
                        value: _InventoryMenuAction.manageHierarchy,
                        child: Row(
                          children: [
                            Icon(
                              Icons.account_tree_outlined,
                              size: 19,
                              color: AppColors.text2Of(ctx),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                widget.isRestaurant
                                    ? 'إدارة الأقسام'
                                    : 'إدارة الأقسام والفئات',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// شريط رأس وأدوات المنتجات المدمج القابل للطي لسطح المكتب:
/// مطوي افتراضياً في صف واحد رفيع لترك أكبر مساحة ممكنة لعرض الأصناف.
class _DesktopInventoryToolbar extends ConsumerStatefulWidget {
  final String mode;
  final _SortKey sort;
  final int totalCount;
  final int shortagesCount;
  final bool canManageCatalog;
  final bool isRestaurant;
  final bool expanded;
  final int activeFilterCount;
  final VoidCallback onToggleExpanded;
  final VoidCallback onAddItem;
  final ValueChanged<String> onModeChanged;
  final ValueChanged<_SortKey> onSortChanged;
  final VoidCallback onOpenShortages;
  final VoidCallback onShareCatalog;
  final VoidCallback onSaveCatalog;
  final VoidCallback onExportCatalog;
  final VoidCallback? onImportCatalog;
  final VoidCallback? onRestoreCatalog;
  final VoidCallback onManageHierarchy;

  const _DesktopInventoryToolbar({
    required this.mode,
    required this.sort,
    required this.totalCount,
    required this.shortagesCount,
    required this.canManageCatalog,
    this.isRestaurant = false,
    this.expanded = false,
    this.activeFilterCount = 0,
    required this.onToggleExpanded,
    required this.onAddItem,
    required this.onModeChanged,
    required this.onSortChanged,
    required this.onOpenShortages,
    required this.onShareCatalog,
    required this.onSaveCatalog,
    required this.onExportCatalog,
    required this.onImportCatalog,
    required this.onRestoreCatalog,
    required this.onManageHierarchy,
  });

  @override
  ConsumerState<_DesktopInventoryToolbar> createState() =>
      _DesktopInventoryToolbarState();
}

class _DesktopInventoryToolbarState
    extends ConsumerState<_DesktopInventoryToolbar> {
  late final TextEditingController _searchCtrl;

  @override
  void initState() {
    super.initState();
    _searchCtrl = TextEditingController(text: ref.read(itemQueryProvider));
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _scan(BuildContext context) async {
    try {
      final code = await scanBarcode(context);
      if (code == null || code.isEmpty || !context.mounted) return;
      ref.read(itemQueryProvider.notifier).state = code;
      showSnack(context, '🔎 تم مسح الرمز: $code');
    } catch (_) {}
  }

  void _handleMenuAction(_InventoryMenuAction action) {
    switch (action) {
      case _InventoryMenuAction.viewList:
        widget.onModeChanged('list');
      case _InventoryMenuAction.viewGrid:
        widget.onModeChanged('grid');
      case _InventoryMenuAction.sort:
        break;
      case _InventoryMenuAction.shareCatalog:
        widget.onShareCatalog();
      case _InventoryMenuAction.saveCatalog:
        widget.onSaveCatalog();
      case _InventoryMenuAction.exportCatalog:
        widget.onExportCatalog();
      case _InventoryMenuAction.importCatalog:
        widget.onImportCatalog?.call();
      case _InventoryMenuAction.restoreCatalog:
        widget.onRestoreCatalog?.call();
      case _InventoryMenuAction.manageHierarchy:
        widget.onManageHierarchy();
    }
  }

  @override
  Widget build(BuildContext context) {
    final q = ref.watch(itemQueryProvider);
    if (_searchCtrl.text != q) {
      _searchCtrl.value = TextEditingValue(
        text: q,
        selection: TextSelection.collapsed(offset: q.length),
      );
    }
    final primary = AppColors.primaryOf(context);
    final danger = AppColors.dangerOf(context);
    final border = AppColors.borderOf(context);
    final surface = AppColors.surfaceOf(context);
    final surface2 = AppColors.surface2Of(context);
    final text = AppColors.textOf(context);
    final text2 = AppColors.text2Of(context);
    final text3 = AppColors.text3Of(context);
    final sortKeys = widget.isRestaurant
        ? _SortKey.values.where((k) => !k.isStock).toList()
        : _SortKey.values;
    final hasFilterBadge =
        widget.activeFilterCount > 0 || widget.shortagesCount > 0;

    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // شريط علوي رفيع موحّد (~42px) — يترك أكبر مساحة ممكنة للأصناف
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            decoration: BoxDecoration(
              color: surface,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: border),
            ),
            child: Row(
              children: [
                Icon(
                  widget.isRestaurant
                      ? Icons.restaurant_menu_rounded
                      : Icons.inventory_2_rounded,
                  size: 18,
                  color: primary,
                ),
                const SizedBox(width: 6),
                Text(
                  '${widget.totalCount}',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w900,
                    color: primary,
                  ),
                ),
                const SizedBox(width: 3),
                Text(
                  context.tr('صنف'),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: text3,
                  ),
                ),
                const SizedBox(width: 10),
                // حقل البحث المدمج
                Expanded(
                  child: SizedBox(
                    height: 34,
                    child: TextField(
                      controller: _searchCtrl,
                      style: TextStyle(fontSize: 12.5, color: text),
                      decoration: InputDecoration(
                        isDense: true,
                        filled: true,
                        fillColor: surface2,
                        hintText: widget.isRestaurant
                            ? 'بحث بالاسم أو الرقم…'
                            : 'بحث بالاسم أو الباركود…',
                        hintStyle: TextStyle(fontSize: 12, color: text3),
                        prefixIcon: Icon(
                          Icons.search_rounded,
                          size: 16,
                          color: text3,
                        ),
                        prefixIconConstraints:
                            const BoxConstraints(minWidth: 32, minHeight: 32),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 6,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: BorderSide(color: border),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: BorderSide(color: border),
                        ),
                        suffixIcon: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (q.isNotEmpty)
                              IconButton(
                                tooltip: context.tr('مسح البحث'),
                                visualDensity: VisualDensity.compact,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                  minWidth: 28,
                                  minHeight: 28,
                                ),
                                icon: Icon(Icons.clear, size: 15, color: text3),
                                onPressed: () => ref
                                    .read(itemQueryProvider.notifier)
                                    .state = '',
                              ),
                            if (!widget.isRestaurant)
                              IconButton(
                                tooltip: context.tr('مسح الباركود'),
                                visualDensity: VisualDensity.compact,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(
                                  minWidth: 28,
                                  minHeight: 28,
                                ),
                                icon: Icon(
                                  Icons.qr_code_scanner_rounded,
                                  size: 16,
                                  color: primary,
                                ),
                                onPressed: () => _scan(context),
                              ),
                          ],
                        ),
                      ),
                      onChanged: (v) =>
                          ref.read(itemQueryProvider.notifier).state = v,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                // تبديل جدول / شبكة مصغّر
                Container(
                  height: 34,
                  decoration: BoxDecoration(
                    color: surface2,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: border),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: context.tr('جدول'),
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 32,
                          minHeight: 32,
                        ),
                        icon: Icon(
                          Icons.table_rows_outlined,
                          size: 16,
                          color: widget.mode != 'grid' ? primary : text3,
                        ),
                        onPressed: () => widget.onModeChanged('list'),
                      ),
                      IconButton(
                        tooltip: context.tr('شبكة'),
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 32,
                          minHeight: 32,
                        ),
                        icon: Icon(
                          Icons.grid_view_rounded,
                          size: 16,
                          color: widget.mode == 'grid' ? primary : text3,
                        ),
                        onPressed: () => widget.onModeChanged('grid'),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                // زر طي/توسيع الفلاتر والأدوات
                InkWell(
                  onTap: widget.onToggleExpanded,
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    height: 34,
                    padding: const EdgeInsets.symmetric(horizontal: 9),
                    decoration: BoxDecoration(
                      color: widget.expanded
                          ? primary.withValues(alpha: 0.12)
                          : surface2,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: widget.expanded
                            ? primary.withValues(alpha: 0.45)
                            : border,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.tune_rounded,
                          size: 15,
                          color: widget.expanded ? primary : text2,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          context.tr('فلاتر'),
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w800,
                            color: widget.expanded ? primary : text,
                          ),
                        ),
                        if (hasFilterBadge) ...[
                          const SizedBox(width: 4),
                          Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              color: widget.shortagesCount > 0 &&
                                      widget.activeFilterCount == 0
                                  ? danger
                                  : primary,
                              shape: BoxShape.circle,
                            ),
                          ),
                        ],
                        Icon(
                          widget.expanded
                              ? Icons.keyboard_arrow_up_rounded
                              : Icons.keyboard_arrow_down_rounded,
                          size: 17,
                          color: widget.expanded ? primary : text3,
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                // زر إضافة صنف مدمج
                SizedBox(
                  height: 34,
                  child: FilledButton.icon(
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      visualDensity: VisualDensity.compact,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                    onPressed: widget.onAddItem,
                    icon: const Icon(Icons.add_rounded, size: 17),
                    label: Text(
                      context.tr('إضافة'),
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ),
                // قائمة المزيد (النواقص / الأقسام / الكتالوج)
                PopupMenuButton<_InventoryMenuAction>(
                  tooltip: context.tr('المزيد'),
                  padding: EdgeInsets.zero,
                  icon: Icon(Icons.more_vert_rounded, size: 19, color: text2),
                  onSelected: _handleMenuAction,
                  itemBuilder: (ctx) => [
                    PopupMenuItem(
                      value: _InventoryMenuAction.manageHierarchy,
                      child: Row(
                        children: [
                          Icon(Icons.account_tree_outlined,
                              size: 17, color: AppColors.primaryOf(ctx)),
                          const SizedBox(width: 8),
                          Text(widget.isRestaurant
                              ? ctx.tr('الأقسام')
                              : ctx.tr('الأقسام والفئات')),
                        ],
                      ),
                    ),
                    const PopupMenuDivider(),
                    PopupMenuItem(
                      value: _InventoryMenuAction.shareCatalog,
                      child: Row(
                        children: [
                          Icon(Icons.share_outlined,
                              size: 17, color: AppColors.infoOf(ctx)),
                          const SizedBox(width: 8),
                          Text(ctx.tr('مشاركة الكتالوج')),
                        ],
                      ),
                    ),
                    PopupMenuItem(
                      value: _InventoryMenuAction.saveCatalog,
                      child: Row(
                        children: [
                          Icon(Icons.save_alt_rounded,
                              size: 17, color: AppColors.greenOf(ctx)),
                          const SizedBox(width: 8),
                          Text(ctx.tr('حفظ الكتالوج')),
                        ],
                      ),
                    ),
                    PopupMenuItem(
                      value: _InventoryMenuAction.exportCatalog,
                      child: Row(
                        children: [
                          Icon(Icons.file_download_outlined,
                              size: 17, color: AppColors.primaryOf(ctx)),
                          const SizedBox(width: 8),
                          Text(ctx.tr('تصدير الكتالوج')),
                        ],
                      ),
                    ),
                    if (widget.canManageCatalog && widget.onImportCatalog != null)
                      PopupMenuItem(
                        value: _InventoryMenuAction.importCatalog,
                        child: Row(
                          children: [
                            Icon(Icons.file_upload_outlined,
                                size: 17, color: AppColors.accentOf(ctx)),
                            const SizedBox(width: 8),
                            Text(ctx.tr('استيراد كتالوج')),
                          ],
                        ),
                      ),
                    if (widget.canManageCatalog &&
                        widget.onRestoreCatalog != null)
                      PopupMenuItem(
                        value: _InventoryMenuAction.restoreCatalog,
                        child: Row(
                          children: [
                            Icon(Icons.restore_page_outlined,
                                size: 17, color: AppColors.primaryOf(ctx)),
                            const SizedBox(width: 8),
                            Text(ctx.tr('استرجاع كتالوج الأصناف')),
                          ],
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
          // صف الأدوات الثانوي يظهر فقط عند فتح «فلاتر»
          if (widget.expanded)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Container(
                    height: 32,
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    decoration: BoxDecoration(
                      color: surface2,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: border),
                    ),
                    child: DropdownButtonHideUnderline(
                      child: DropdownButton<_SortKey>(
                        value: sortKeys.contains(widget.sort)
                            ? widget.sort
                            : _SortKey.nameAsc,
                        isDense: true,
                        icon: const Icon(Icons.keyboard_arrow_down_rounded,
                            size: 16),
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: text,
                        ),
                        items: [
                          for (final k in sortKeys)
                            DropdownMenuItem(
                              value: k,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(k.icon, size: 14, color: primary),
                                  const SizedBox(width: 5),
                                  Text(k.label),
                                ],
                              ),
                            ),
                        ],
                        onChanged: (v) {
                          if (v != null) widget.onSortChanged(v);
                        },
                      ),
                    ),
                  ),
                  if (!widget.isRestaurant)
                    SizedBox(
                      height: 32,
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 9),
                          visualDensity: VisualDensity.compact,
                          foregroundColor:
                              widget.shortagesCount > 0 ? danger : text2,
                          side: BorderSide(
                            color: widget.shortagesCount > 0
                                ? danger.withValues(alpha: 0.45)
                                : border,
                          ),
                        ),
                        onPressed: widget.onOpenShortages,
                        icon: const Icon(Icons.assignment_late_outlined,
                            size: 15),
                        label: Text(
                          widget.shortagesCount > 0
                              ? 'النواقص (${widget.shortagesCount})'
                              : 'النواقص',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                    ),
                  SizedBox(
                    height: 32,
                    child: OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 9),
                        visualDensity: VisualDensity.compact,
                      ),
                      onPressed: widget.onManageHierarchy,
                      icon: const Icon(Icons.account_tree_outlined, size: 15),
                      label: Text(
                        widget.isRestaurant ? 'الأقسام' : 'الأقسام والفئات',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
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

/// جدول بيانات الأصناف المؤسسي لسطح المكتب.
class _DesktopInventoryTable extends ConsumerWidget {
  final List<Item> items;
  final List<ItemCategory> roots;
  final List<Section> sections;
  final bool isRestaurant;
  final bool canEditItems;
  final bool canSeeCost;
  final bool selectionMode;
  final Set<int> selectedItemIds;
  final String Function(Item) badgeOf;
  final ValueChanged<int?> onToggleSelect;
  final VoidCallback onRefresh;

  const _DesktopInventoryTable({
    required this.items,
    required this.roots,
    required this.sections,
    required this.isRestaurant,
    required this.canEditItems,
    required this.canSeeCost,
    required this.selectionMode,
    required this.selectedItemIds,
    required this.badgeOf,
    required this.onToggleSelect,
    required this.onRefresh,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final columns = <DesktopTableColumn>[
      const DesktopTableColumn(
        label: '#',
        minWidth: 52,
        flex: 0,
        alignment: AlignmentDirectional.center,
      ),
      const DesktopTableColumn(
        label: 'الصنف والباركود',
        minWidth: 210,
        flex: 3,
      ),
      DesktopTableColumn(
        label: isRestaurant ? 'القسم' : 'القسم / الفئة',
        minWidth: 130,
        flex: 2,
      ),
      if (canSeeCost)
        const DesktopTableColumn(
          label: 'سعر الشراء',
          minWidth: 92,
          flex: 1,
          alignment: AlignmentDirectional.centerEnd,
        ),
      const DesktopTableColumn(
        label: 'سعر البيع',
        minWidth: 92,
        flex: 1,
        alignment: AlignmentDirectional.centerEnd,
      ),
      if (!isRestaurant) ...[
        const DesktopTableColumn(
          label: 'الرصيد',
          minWidth: 90,
          flex: 1,
          alignment: AlignmentDirectional.center,
        ),
        const DesktopTableColumn(
          label: 'الحالة',
          minWidth: 92,
          flex: 1,
          alignment: AlignmentDirectional.center,
        ),
      ],
      const DesktopTableColumn(
        label: 'إجراءات',
        minWidth: 136,
        flex: 2,
        alignment: AlignmentDirectional.centerEnd,
      ),
    ];

    final rows = <DesktopTableRowData>[
      for (var i = 0; i < items.length; i++)
        _buildRow(context, ref, i, items[i]),
    ];

    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 12),
      child: DesktopDataTable(
        columns: columns,
        rows: rows,
        shrinkWrap: false,
        rowMinHeight: 54,
      ),
    );
  }

  DesktopTableRowData _buildRow(
    BuildContext context,
    WidgetRef ref,
    int index,
    Item item,
  ) {
    final selected = item.id != null && selectedItemIds.contains(item.id);
    final isNeg = item.quantity < 0;
    final warnColor = isNeg || item.out
        ? AppColors.dangerOf(context)
        : (item.low ? AppColors.accentOf(context) : AppColors.greenOf(context));
    final warnText = isNeg
        ? 'سالب (${Fmt.qty(item.quantity)})'
        : (item.out ? 'نفد' : (item.low ? 'قارب النفاد' : 'متوفر'));
    final badge = badgeOf(item);

    return DesktopTableRowData(
      rowTint: selected
          ? AppColors.primaryOf(context).withValues(alpha: 0.08)
          : null,
      onTap: selectionMode
          ? () => onToggleSelect(item.id)
          : canEditItems
              ? () => openItemForm(context, ref, item: item)
              : () => _itemQuickMenu(context, ref, item),
      cells: [
        if (selectionMode)
          Checkbox(
            value: selected,
            onChanged: (_) => onToggleSelect(item.id),
          )
        else
          Text(
            '${index + 1}',
            style: desktopTabularStyle(
              context,
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: AppColors.text3Of(context),
            ),
          ),
        Row(
          children: [
            if (isRestaurant)
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: AppColors.primarySoftOf(context),
                  borderRadius: BorderRadius.circular(8),
                ),
                alignment: Alignment.center,
                child: Icon(
                  Icons.restaurant_menu_rounded,
                  size: 17,
                  color: AppColors.primaryOf(context),
                ),
              )
            else
              SizedBox(
                width: 36,
                height: 36,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: _ItemThumb(image: item.image),
                ),
              ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    item.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w800,
                      color: AppColors.textOf(context),
                    ),
                  ),
                  if ((!isRestaurant &&
                          (item.sku.isNotEmpty || item.unit.isNotEmpty)) ||
                      (item.hasExpiry &&
                          (item.isExpired || item.isExpiringSoon())))
                    Text(
                      [
                        if (!isRestaurant && item.sku.isNotEmpty) item.sku,
                        if (!isRestaurant && item.unit.isNotEmpty) item.unit,
                        if (!isRestaurant &&
                            item.hasExpiry &&
                            (item.isExpired || item.isExpiringSoon()))
                          (item.isExpired
                              ? 'منتهي ${item.expiryDate}'
                              : 'ينتهي ${item.expiryDate}'),
                      ].join(' • '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: (item.isExpired || item.isExpiringSoon())
                            ? AppColors.dangerOf(context)
                            : AppColors.text3Of(context),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
        Text(
          badge.isEmpty ? 'بدون تصنيف' : badge,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: AppColors.text2Of(context),
          ),
        ),
        if (canSeeCost)
          Text(
            Fmt.money(item.buyPrice, 0),
            style: desktopTabularStyle(
              context,
              fontSize: 12.5,
              color: AppColors.infoOf(context),
            ),
          ),
        Text(
          Fmt.money(item.sellPrice, 0),
          style: desktopTabularStyle(
            context,
            fontSize: 13,
            fontWeight: FontWeight.w900,
            color: AppColors.greenOf(context),
          ),
        ),
        if (!isRestaurant) ...[
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '${Fmt.qty(item.quantity)} ${item.unit}',
                style: desktopTabularStyle(
                  context,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w900,
                  color: warnColor,
                ),
              ),
              if (item.minQuantity > 0)
                Text(
                  'حد ${Fmt.money(item.minQuantity, 0)}',
                  style: TextStyle(
                    fontSize: 10,
                    color: AppColors.text3Of(context),
                  ),
                ),
            ],
          ),
          DesktopStatusBadge(
            label: warnText,
            color: warnColor,
          ),
        ],
        Wrap(
          spacing: 2,
          runSpacing: 2,
          alignment: WrapAlignment.end,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (!isRestaurant)
              IconButton(
                tooltip: context.tr('تتبع الحركات'),
                style: IconButton.styleFrom(
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  minimumSize: const Size(26, 26),
                  padding: EdgeInsets.zero,
                ),
                onPressed: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => ItemStockHistoryScreen(
                        itemId: item.id ?? 0,
                        itemName: item.name,
                        currentQty: item.quantity,
                        unit: item.unit,
                      ),
                    ),
                  );
                },
                icon: Icon(Icons.history_rounded,
                    size: 17, color: AppColors.text2Of(context)),
              ),
            if (canEditItems) ...[
              IconButton(
                tooltip: context.tr('نقل'),
                style: IconButton.styleFrom(
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  minimumSize: const Size(26, 26),
                  padding: EdgeInsets.zero,
                ),
                onPressed: () => openMoveItemsSheet(
                  context,
                  ref,
                  itemsToMove: <Item>[item],
                ),
                icon: Icon(Icons.drive_file_move_outlined,
                    size: 17, color: AppColors.primaryOf(context)),
              ),
              IconButton(
                tooltip: context.tr('تعديل'),
                style: IconButton.styleFrom(
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  minimumSize: const Size(26, 26),
                  padding: EdgeInsets.zero,
                ),
                onPressed: () => openItemForm(context, ref, item: item),
                icon: Icon(Icons.edit_outlined,
                    size: 17, color: AppColors.primaryOf(context)),
              ),
              IconButton(
                tooltip: context.tr('حذف'),
                style: IconButton.styleFrom(
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  minimumSize: const Size(26, 26),
                  padding: EdgeInsets.zero,
                ),
                onPressed: () async {
                  final container = ProviderScope.containerOf(
                    context,
                    listen: false,
                  );
                  final ok = await confirmDialog(
                    context,
                    title: 'حذف الصنف',
                    message:
                        'سيُنقل «${item.name}» إلى سلة المهملات ويمكن استرجاعه.',
                    confirmText: 'حذف الصنف',
                    danger: true,
                  );
                  if (!ok || item.id == null) return;
                  final repo = ref.read(repoProvider);
                  await repo.deleteItem(item.id!);
                  final trashId = await repo.latestTrashIdForStore('items');
                  onRefresh();
                  if (context.mounted) {
                    if (trashId != null) {
                      showUndoDeleteSnack(
                        context,
                        message: 'نُقل الصنف إلى سلة المهملات',
                        onUndo: () async {
                          await repo.restoreFromTrash(trashId);
                          container.read(refreshProvider.notifier).state++;
                          onRefresh();
                        },
                      );
                    } else {
                      showSnack(context, 'نُقل الصنف إلى سلة المهملات');
                    }
                  }
                },
                icon: Icon(Icons.delete_outline,
                    size: 17, color: AppColors.dangerOf(context)),
              ),
            ] else
              IconButton(
                tooltip: context.tr('خيارات'),
                style: IconButton.styleFrom(
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  minimumSize: const Size(26, 26),
                  padding: EdgeInsets.zero,
                ),
                onPressed: () => _itemQuickMenu(context, ref, item),
                icon: Icon(Icons.more_horiz_rounded,
                    size: 18, color: AppColors.text2Of(context)),
              ),
          ],
        ),
      ],
    );
  }
}

OutlineInputBorder _pill(Color c) => OutlineInputBorder(
      borderRadius: BorderRadius.circular(999), borderSide: BorderSide(color: c));

/// (2026-09-22) لوح إدارة الفئات: تعديل الاسم، إضافة فئة فرعية، والحذف
/// مع ترقية الأبناء — كان الوصول إليها من بطاقة الفئة القديمة فقط.
Future<void> openCategoryManager(
  BuildContext context,
  WidgetRef ref,
  List<ItemCategory> roots,
  List<Section> sections,
) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) {
        // ارتفاع صريح (70٪ من الشاشة) بدل DraggableScrollableSheet داخل
        // صحيفة سفلية — الأخير ينهار إلى صفر حين يقيس نفسه بلا قيد.
        final h = MediaQuery.sizeOf(ctx).height * .70;
        return SizedBox(
          height: h,
          child: _CategoryManager(roots: roots, sections: sections),
        );
      },
    ).whenComplete(() => bump(ref));

/// (2026-09-22) شريط التنقل المزدوج (Dual-Pill):
///   الصف الأول: أقسام المتجر [الكل] [عام] [قسم…] + زر [+ قسم].
///   الصف الثاني: فئات القسم المختار + [كل الفئات].
///   الصف الثالث: الفئات الفرعية للفئة المختارة (إن وُجدت).
class _HierarchyFilterBar extends StatelessWidget {
  final List<Section> sections;
  final List<ItemCategory> roots;
  final int? sectionId;
  final int? rootId;
  final int? subId;
  final bool isRestaurant;
  final ValueChanged<int?> onSection;
  final ValueChanged<int?> onRoot;
  final ValueChanged<int?> onSub;
  final void Function(int? rootId, int? subId) onRootAndSub;
  final void Function(int? sectionId) onAddCategory;
  final void Function(int? parentId, int? sectionId) onAddSubcategory;
  final VoidCallback onAddSection;
  final VoidCallback onManage;

  const _HierarchyFilterBar({
    required this.sections,
    required this.roots,
    required this.sectionId,
    required this.rootId,
    required this.subId,
    this.isRestaurant = false,
    required this.onSection,
    required this.onRoot,
    required this.onSub,
    required this.onRootAndSub,
    required this.onAddCategory,
    required this.onAddSubcategory,
    required this.onAddSection,
    required this.onManage,
  });

  List<ItemCategory> _rootsOfSection() {
    if (sectionId == null) return roots;
    final activeSectionIds = sections.map((s) => s.id).toSet();
    if (sectionId == kGeneralSectionId) {
      return roots
          .where((c) =>
              c.sectionId == null || !activeSectionIds.contains(c.sectionId))
          .toList();
    }
    return roots.where((c) => c.sectionId == sectionId).toList();
  }

  @override
  Widget build(BuildContext context) {
    final activeSectionIds = sections.map((s) => s.id).toSet();
    final visibleRoots = _rootsOfSection();
    final selectedRoot = visibleRoots.cast<ItemCategory?>().firstWhere(
          (c) => c?.id == rootId,
          orElse: () => null,
        );

    final activeId = subId ?? rootId;
    final activeCat = findCategoryInTree(activeId, visibleRoots) ?? selectedRoot;
    final categoryPath = getCategoryPath(activeId, visibleRoots);

    // تحديد الفئة الأب لشريط الأزرار الأفقي (Drill-down لأي عمق)
    final ItemCategory? drillParent;
    if (activeCat != null && activeCat.hasChildren) {
      drillParent = activeCat;
    } else if (categoryPath.length >= 2) {
      drillParent = categoryPath[categoryPath.length - 2];
    } else {
      drillParent = selectedRoot;
    }
    final subs = drillParent?.children ?? const <ItemCategory>[];

    final sec = sections.cast<Section?>().firstWhere(
          (x) => x?.id == sectionId,
          orElse: () => null,
        );

    final sectionOptions = <HierarchyOption>[
      HierarchyOption(
        id: null,
        label: 'كل الأقسام',
        icon: IconCatalog.of(isRestaurant ? 'restaurant' : 'apps'),
        tone: AppTone.blue,
        badge: isRestaurant ? '${sections.length} قسم' : '${roots.length} فئة',
      ),
      HierarchyOption(
        id: kGeneralSectionId,
        label: 'عام',
        icon: IconCatalog.of('category'),
        tone: AppTone.sand,
        badge: isRestaurant
            ? 'بدون قسم'
            : '${roots.where((c) => c.sectionId == null || !activeSectionIds.contains(c.sectionId)).length} فئة',
      ),
      for (final x in sections)
        HierarchyOption(
          id: x.id,
          label: x.name,
          icon: IconCatalog.of(x.effectiveIcon),
          tone: toneOf(x.colorHex.isNotEmpty ? x.colorHex : ''),
          badge: isRestaurant
              ? 'قسم'
              : '${roots.where((c) => c.sectionId == x.id).length} فئة',
        ),
    ];

    Future<void> pickSection() async {
      final pick = await showHierarchySheet(
        context: context,
        title: 'اختر القسم',
        titleIcon: Icons.storefront_outlined,
        selectedId: sectionId,
        options: sectionOptions,
        actions: <HierarchyAction>[
          HierarchyAction(
            label: 'قسم جديد',
            icon: Icons.add_business_outlined,
            onTap: onAddSection,
          ),
          HierarchyAction(
            label: 'إدارة',
            icon: Icons.tune_rounded,
            onTap: onManage,
          ),
        ],
      );
      if (pick != null) onSection(pick.id);
    }

    if (isRestaurant) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
        child: Row(
          children: [
            Expanded(
              child: HierarchyDropdown(
                label: sec?.name ??
                    (sectionId == kGeneralSectionId ? 'عام' : 'كل الأقسام'),
                icon: sec == null
                    ? IconCatalog.of(sectionId == kGeneralSectionId
                        ? 'category'
                        : 'restaurant')
                    : IconCatalog.of(sec.effectiveIcon),
                tone: sec == null
                    ? AppTone.blue
                    : toneOf(sec.colorHex.isNotEmpty ? sec.colorHex : ''),
                badge: sectionId == null ? '${sections.length} قسم' : 'محدد',
                active: sectionId != null,
                onTap: pickSection,
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              width: 46,
              height: 46,
              child: IconButton.outlined(
                tooltip: context.tr('قسم جديد'),
                style: IconButton.styleFrom(
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                  ),
                ),
                onPressed: onAddSection,
                icon: const Icon(Icons.add_business_outlined, size: 20),
              ),
            ),
            const SizedBox(width: 6),
            SizedBox(
              width: 46,
              height: 46,
              child: IconButton.outlined(
                tooltip: context.tr('إدارة الأقسام'),
                style: IconButton.styleFrom(
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(AppRadius.pill),
                  ),
                ),
                onPressed: onManage,
                icon: const Icon(Icons.tune_rounded, size: 20),
              ),
            ),
          ],
        ),
      );
    }

    // خيارات الفئات تعرض الشجرة كاملة لأي عمق مع ربط كل فرع بجذره الرئيسي
    final rootOfDescendant = <int, int>{};
    final cleanRootOptions = <HierarchyOption>[
      HierarchyOption(
        id: null,
        label: 'كل الفئات',
        icon: IconCatalog.of('widgets'),
        tone: AppTone.blue,
        badge: '${visibleRoots.length} فئة',
      ),
    ];

    void addCategoryTreeOptions(
      ItemCategory node,
      ItemCategory root,
      List<String> ancestorNames,
      int depth,
    ) {
      final pathNames = [...ancestorNames, node.name];
      if (depth == 0) {
        cleanRootOptions.add(
          HierarchyOption(
            id: node.id,
            label: node.name,
            icon: IconCatalog.of(node.iconKey),
            tone: toneOf(node.colorHex.isNotEmpty ? node.colorHex : ''),
            badge: node.hasChildren ? '${node.children.length} فرع' : 'فئة',
          ),
        );
      } else {
        if (node.id != null && root.id != null) {
          rootOfDescendant[node.id!] = root.id!;
        }
        final effectiveColor = node.colorHex.isNotEmpty
            ? node.colorHex
            : (root.colorHex.isNotEmpty ? root.colorHex : '');
        cleanRootOptions.add(
          HierarchyOption(
            id: node.id,
            label: '${"  " * (depth - 1)}↳ ${pathNames.join(" › ")}',
            icon: Icons.subdirectory_arrow_left_rounded,
            tone: toneOf(effectiveColor),
            badge: node.hasChildren ? '${node.children.length} فرع' : 'فرعية',
          ),
        );
      }
      for (final child in node.children) {
        addCategoryTreeOptions(child, root, pathNames, depth + 1);
      }
    }

    for (final c in visibleRoots) {
      addCategoryTreeOptions(c, c, const [], 0);
    }

    Future<void> pickRoot() async {
      final targetParent = activeCat ?? selectedRoot;
      final pick = await showHierarchySheet(
        context: context,
        title: 'اختر الفئة أو الفئة الفرعية',
        titleIcon: Icons.category_outlined,
        selectedId: subId ?? rootId,
        options: cleanRootOptions,
        actions: <HierarchyAction>[
          HierarchyAction(
            label: 'فئة رئيسية',
            icon: Icons.create_new_folder_outlined,
            onTap: () => onAddCategory(
              sectionId == kGeneralSectionId ? null : sectionId,
            ),
          ),
          if (targetParent?.id != null)
            HierarchyAction(
              label: 'فئة فرعية',
              icon: Icons.account_tree_outlined,
              onTap: () => onAddSubcategory(
                targetParent!.id,
                targetParent.sectionId ??
                    selectedRoot?.sectionId ??
                    (sectionId == kGeneralSectionId ? null : sectionId),
              ),
            ),
          HierarchyAction(
            label: 'إدارة',
            icon: Icons.tune_rounded,
            onTap: onManage,
          ),
        ],
      );
      if (pick != null) {
        final chosenId = pick.id;
        if (chosenId != null && rootOfDescendant.containsKey(chosenId)) {
          onRootAndSub(rootOfDescendant[chosenId], chosenId);
        } else {
          onRoot(chosenId);
        }
      }
    }

    final hasActivePath = sectionId != null || rootId != null || subId != null;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
      child: LayoutBuilder(builder: (context, box) {
        final wide = box.maxWidth >= 400;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: HierarchyDropdown(
                    label: sec?.name ??
                        (sectionId == kGeneralSectionId ? 'عام' : 'كل الأقسام'),
                    icon: sec == null
                        ? IconCatalog.of(
                            sectionId == kGeneralSectionId ? 'category' : 'apps')
                        : IconCatalog.of(sec.effectiveIcon),
                    tone: sec == null
                        ? AppTone.blue
                        : toneOf(sec.colorHex.isNotEmpty ? sec.colorHex : ''),
                    badge: '${visibleRoots.length} فئة',
                    active: sectionId != null,
                    onTap: pickSection,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: HierarchyDropdown(
                    label: categoryPath.isNotEmpty
                        ? categoryPath.map((c) => c.name).join(' › ')
                        : (selectedRoot?.name ?? 'كل الفئات'),
                    icon: selectedRoot == null
                        ? IconCatalog.of('widgets')
                        : IconCatalog.of(
                            activeCat?.iconKey.isNotEmpty == true
                                ? activeCat!.iconKey
                                : selectedRoot.iconKey,
                          ),
                    tone: selectedRoot == null
                        ? AppTone.blue
                        : toneOf(selectedRoot.colorHex.isNotEmpty
                            ? selectedRoot.colorHex
                            : ''),
                    badge: activeCat == null
                        ? '${visibleRoots.length}'
                        : (activeCat.hasChildren
                            ? '${activeCat.children.length} فرع'
                            : (activeCat.parentId != null ? 'فرعية' : 'فئة')),
                    active: rootId != null,
                    onTap: pickRoot,
                  ),
                ),
                if (wide) ...[
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 46,
                    height: 46,
                    child: IconButton.outlined(
                      tooltip: context.tr('قسم جديد'),
                      style: IconButton.styleFrom(
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                        ),
                      ),
                      onPressed: onAddSection,
                      icon: const Icon(Icons.add_business_outlined, size: 20),
                    ),
                  ),
                  const SizedBox(width: 6),
                  SizedBox(
                    width: 46,
                    height: 46,
                    child: IconButton.outlined(
                      tooltip: context.tr('إدارة الأقسام والفئات'),
                      style: IconButton.styleFrom(
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(AppRadius.pill),
                        ),
                      ),
                      onPressed: onManage,
                      icon: const Icon(Icons.tune_rounded, size: 20),
                    ),
                  ),
                ],
              ],
            ),
            // شريط مسار التصفح التفاعلي (Breadcrumb) لأي عمق شجري
            if (hasActivePath) ...[
              const SizedBox(height: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: AppColors.surfaceOf(context),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: AppColors.borderOf(context)),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.account_tree_outlined,
                      size: 14,
                      color: AppColors.primaryOf(context),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            _BreadcrumbCrumb(
                              label: 'الكل',
                              active: false,
                              onTap: () => onSection(null),
                            ),
                            if (sectionId != null) ...[
                              const _BreadcrumbSep(),
                              _BreadcrumbCrumb(
                                label: sec?.name ??
                                    (sectionId == kGeneralSectionId
                                        ? 'عام'
                                        : 'القسم'),
                                active: rootId == null,
                                onTap: () => onRoot(null),
                              ),
                            ],
                            for (int i = 0; i < categoryPath.length; i++) ...[
                              const _BreadcrumbSep(),
                              _BreadcrumbCrumb(
                                label: categoryPath[i].name,
                                active: i == categoryPath.length - 1,
                                onTap: () {
                                  if (i == 0) {
                                    onSub(null);
                                  } else {
                                    onSub(categoryPath[i].id);
                                  }
                                },
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    if (activeCat != null)
                      InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () => onAddSubcategory(
                          activeCat.id,
                          activeCat.sectionId ??
                              selectedRoot?.sectionId ??
                              (sectionId == kGeneralSectionId
                                  ? null
                                  : sectionId),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.add_circle_outline,
                                size: 13,
                                color: AppColors.primaryOf(context),
                              ),
                              const SizedBox(width: 3),
                              Text(
                                'فرعية',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: AppColors.primaryOf(context),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    const SizedBox(width: 4),
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => onSection(null),
                      child: Padding(
                        padding: const EdgeInsets.all(2),
                        child: Icon(
                          Icons.close_rounded,
                          size: 16,
                          color: AppColors.text3Of(context),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            // شرائح الفئات الفرعية المتعددة المستويات (تظهر بسلاسة عند اختيار فئة رئيسية أو فرعية لها أبناء)
            if (subs.isNotEmpty) ...[
              const SizedBox(height: 6),
              SizedBox(
                height: 32,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  children: [
                    _SubcategoryPill(
                      label:
                          'كل ${drillParent?.name ?? selectedRoot?.name ?? "الفروع"} (${subs.length})',
                      selected: activeCat?.id == drillParent?.id,
                      onTap: () => onSub(
                        drillParent?.id == rootId ? null : drillParent?.id,
                      ),
                    ),
                    for (final c in subs)
                      Padding(
                        padding: const EdgeInsetsDirectional.only(start: 6),
                        child: _SubcategoryPill(
                          label: c.hasChildren
                              ? '${c.name} (${c.children.length})'
                              : c.name,
                          selected: activeCat?.id == c.id,
                          onTap: () => onSub(
                            activeCat?.id == c.id
                                ? (drillParent?.id == rootId
                                    ? null
                                    : drillParent?.id)
                                : c.id,
                          ),
                        ),
                      ),
                    Padding(
                      padding: const EdgeInsetsDirectional.only(start: 6),
                      child: ActionChip(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        avatar: Icon(
                          Icons.add,
                          size: 14,
                          color: AppColors.primaryOf(context),
                        ),
                        label: Text(
                          context.tr('فرع جديد'),
                          style: const TextStyle(fontSize: 11.5),
                        ),
                        onPressed: () => onAddSubcategory(
                          (activeCat ?? drillParent)?.id,
                          (activeCat ?? drillParent)?.sectionId ??
                              selectedRoot?.sectionId ??
                              (sectionId == kGeneralSectionId
                                  ? null
                                  : sectionId),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        );
      }),
    );
  }
}

class _BreadcrumbCrumb extends StatelessWidget {
  final String label;
  final bool active;
  final VoidCallback onTap;

  const _BreadcrumbCrumb({
    required this.label,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: active ? null : onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: active ? FontWeight.w800 : FontWeight.w600,
            color: active
                ? AppColors.primaryOf(context)
                : AppColors.text2Of(context),
          ),
        ),
      ),
    );
  }
}

class _BreadcrumbSep extends StatelessWidget {
  const _BreadcrumbSep();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Icon(
        Icons.chevron_left_rounded,
        size: 14,
        color: AppColors.text3Of(context),
      ),
    );
  }
}

class _SubcategoryPill extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _SubcategoryPill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final primary = AppColors.primaryOf(context);
    return Material(
      color: selected ? primary : AppColors.surfaceOf(context),
      borderRadius: BorderRadius.circular(999),
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: selected ? primary : AppColors.borderOf(context),
            ),
          ),
          alignment: Alignment.center,
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
              color: selected ? Colors.white : AppColors.textOf(context),
            ),
          ),
        ),
      ),
    );
  }
}

class _CategoryManager extends ConsumerStatefulWidget {
  final List<ItemCategory> roots;
  final List<Section> sections;

  const _CategoryManager({required this.roots, required this.sections});

  @override
  ConsumerState<_CategoryManager> createState() => _CategoryManagerState();
}

class _CategoryManagerState extends ConsumerState<_CategoryManager> {
  bool _insideSection = false;
  int? _selectedSectionId;
  final List<int> _categoryStack = <int>[];

  Future<void> _deleteCategory(ItemCategory c) async {
    final ok = await confirmDialog(
      context,
      title: 'حذف الفئة',
      message: c.hasChildren
          ? 'سيتم حذف «${c.name}» وترقية ${c.children.length} فئة فرعية '
              'إلى المستوى الأعلى (لا تُحذف).'
          : 'سيتم حذف الفئة «${c.name}» وفك ربط أصنافها بها — '
              'الأصناف نفسها لن تُحذف.',
      confirmText: 'حذف الفئة',
      danger: true,
    );
    if (ok != true || c.id == null) return;
    await ref.read(repoProvider).deleteItemCategory(c.id!);
    bump(ref);
    if (!mounted) return;
    setState(() {
      _categoryStack.removeWhere((id) => id == c.id);
    });
    showSnack(context, 'حُذفت الفئة وبقيت الأصناف محفوظة');
  }

  Future<void> _deleteSection(Section sec, int ownedCount) async {
    final ok = await confirmDialog(
      context,
      title: 'حذف القسم',
      message: ownedCount > 0
          ? 'سيتم حذف القسم «${sec.name}» وجميع الفئات التابعة له ($ownedCount فئة) نهائياً.\n'
              'لن تُحذف المنتجات وسيتم فك ارتباطها.'
          : 'سيتم حذف القسم «${sec.name}».',
      confirmText: 'حذف القسم وفئاته',
      danger: true,
    );
    if (ok != true || sec.id == null) return;
    await ref.read(repoProvider).deleteSection(sec.id!);
    bump(ref);
    if (!mounted) return;
    if (_insideSection && _selectedSectionId == sec.id) {
      setState(() {
        _insideSection = false;
        _selectedSectionId = null;
        _categoryStack.clear();
      });
    }
    showSnack(context, 'حُذف القسم وكافة فئاته التابعة');
  }

  @override
  Widget build(BuildContext context) {
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final roots =
        ref.watch(itemCategoryTreeProvider).valueOrNull ?? widget.roots;
    final sections =
        ref.watch(sectionsProvider).valueOrNull ?? widget.sections;

    if (isRestaurant) {
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Row(
              children: [
                Icon(
                  Icons.restaurant_menu_rounded,
                  color: AppColors.primaryOf(context),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'الأقسام',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      Text(
                        'نظّم قائمة المطعم والكافيه في أقسام واضحة',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppColors.text3Of(context),
                        ),
                      ),
                    ],
                  ),
                ),
                FilledButton.tonalIcon(
                  onPressed: () => openSectionForm(context, ref),
                  icon: const Icon(Icons.add_business_outlined, size: 18),
                  label: Text(context.tr('قسم جديد')),
                ),
              ],
            ),
          ),
          Expanded(
            child: sections.isEmpty
                ? const EmptyState(
                    icon: Icons.storefront_outlined,
                    title: 'لا توجد أقسام بعد',
                    message: 'أضف أول قسم (مثل: المشروبات، المأكولات) ثم أضف الأصناف داخله.',
                  )
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(12, 2, 12, 18),
                    itemCount: sections.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (ctx, i) {
                      final sec = sections[i];
                      final tone = toneOf(sec.colorHex.isNotEmpty ? sec.colorHex : '');
                      return Card(
                        margin: EdgeInsets.zero,
                        child: ListTile(
                          leading: Container(
                            width: 42,
                            height: 42,
                            decoration: BoxDecoration(
                              color: tone.backgroundOf(ctx),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Icon(
                              IconCatalog.of(sec.effectiveIcon),
                              color: tone.foregroundOf(ctx),
                              size: 22,
                            ),
                          ),
                          title: Text(
                            sec.name,
                            style: const TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 14.5,
                            ),
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                tooltip: ctx.tr('تعديل القسم'),
                                icon: const Icon(Icons.edit_outlined, size: 19),
                                onPressed: () =>
                                    openSectionForm(ctx, ref, section: sec),
                              ),
                              IconButton(
                                visualDensity: VisualDensity.compact,
                                tooltip: ctx.tr('حذف القسم'),
                                icon: Icon(
                                  Icons.delete_outline,
                                  size: 19,
                                  color: AppColors.dangerOf(ctx),
                                ),
                                onPressed: () => _deleteSection(sec, 0),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      );
    }

    if (roots.isEmpty && sections.isEmpty) {
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
            child: Row(
              children: [
                const Icon(Icons.account_tree_outlined),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'الأقسام والفئات',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
                  ),
                ),
                TextButton.icon(
                  onPressed: () => openSectionForm(context, ref),
                  icon: const Icon(Icons.add_business_outlined, size: 18),
                  label: Text(context.tr('قسم جديد')),
                ),
              ],
            ),
          ),
          const Expanded(
            child: EmptyState(
              icon: Icons.folder_off_outlined,
              title: 'لا توجد أقسام أو فئات بعد',
              message: 'أضف قسماً رئيسياً، ثم فئاته، ثم أصنافه.',
            ),
          ),
        ],
      );
    }

    final activeSectionIds = sections.map((s) => s.id).toSet();
    final bySection = <int?, List<ItemCategory>>{};
    for (final c in roots) {
      final secId =
          (c.sectionId != null && activeSectionIds.contains(c.sectionId))
              ? c.sectionId
              : null;
      bySection.putIfAbsent(secId, () => <ItemCategory>[]).add(c);
    }

    // تصحيح المسار تلقائياً إذا حُذف القسم أو إحدى الفئات المفتوحة.
    var effectiveInside = _insideSection;
    var effectiveSecId = _selectedSectionId;
    if (effectiveInside &&
        effectiveSecId != null &&
        !activeSectionIds.contains(effectiveSecId)) {
      effectiveInside = false;
      effectiveSecId = null;
    }

    final resolvedChain = <ItemCategory>[];
    if (effectiveInside) {
      for (final cid in _categoryStack) {
        final found = findCategoryInTree(cid, roots);
        if (found != null) {
          resolvedChain.add(found);
        } else {
          break;
        }
      }
    }

    // المستوى 0: عرض الأقسام الرئيسية فقط.
    if (!effectiveInside) {
      final groups = <({
        int? id,
        Section? section,
        String name,
        IconData icon,
        AppTone tone,
        int catCount,
      })>[
        for (final sec in sections)
          (
            id: sec.id,
            section: sec,
            name: sec.name,
            icon: IconCatalog.of(sec.effectiveIcon),
            tone: toneOf(sec.colorHex.isNotEmpty ? sec.colorHex : ''),
            catCount: (bySection[sec.id] ?? const []).length,
          ),
        if ((bySection[null] ?? const []).isNotEmpty)
          (
            id: null,
            section: null,
            name: 'عام (بدون قسم)',
            icon: IconCatalog.of('category'),
            tone: AppTone.sand,
            catCount: (bySection[null] ?? const []).length,
          ),
      ];

      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Row(
              children: [
                Icon(
                  Icons.account_tree_outlined,
                  color: AppColors.primaryOf(context),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'الأقسام والفئات',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      Text(
                        'اضغط على أي قسم لعرض فئاته',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: AppColors.text3Of(context),
                        ),
                      ),
                    ],
                  ),
                ),
                FilledButton.tonalIcon(
                  onPressed: () => openSectionForm(context, ref),
                  icon: const Icon(Icons.add_business_outlined, size: 18),
                  label: Text(context.tr('قسم جديد')),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView.separated(
              padding: const EdgeInsets.fromLTRB(12, 2, 12, 18),
              itemCount: groups.length,
              separatorBuilder: (_, __) => const SizedBox(height: 8),
              itemBuilder: (ctx, i) {
                final g = groups[i];
                final badgeBg = g.tone.backgroundOf(ctx);
                final badgeFg = g.tone.foregroundOf(ctx);
                return Card(
                  margin: EdgeInsets.zero,
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => setState(() {
                      _insideSection = true;
                      _selectedSectionId = g.id;
                      _categoryStack.clear();
                    }),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 42,
                            height: 42,
                            decoration: BoxDecoration(
                              color: badgeBg,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Icon(g.icon, color: badgeFg, size: 22),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  g.name,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w800,
                                    fontSize: 14.5,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  g.catCount == 0
                                      ? 'لا توجد فئات بعد — اضغط للإضافة'
                                      : '${g.catCount} فئة رئيسية',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: AppColors.text2Of(ctx),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (g.section != null) ...[
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              tooltip: ctx.tr('تعديل القسم'),
                              icon: const Icon(Icons.edit_outlined, size: 19),
                              onPressed: () => openSectionForm(
                                ctx,
                                ref,
                                section: g.section,
                              ),
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              tooltip: ctx.tr('حذف القسم'),
                              icon: Icon(
                                Icons.delete_outline,
                                size: 19,
                                color: AppColors.dangerOf(ctx),
                              ),
                              onPressed: () =>
                                  _deleteSection(g.section!, g.catCount),
                            ),
                          ],
                          Icon(
                            Icons.chevron_left_rounded,
                            color: AppColors.text3Of(ctx),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      );
    }

    final currentSection = effectiveSecId == null
        ? null
        : sections.cast<Section?>().firstWhere(
              (s) => s?.id == effectiveSecId,
              orElse: () => null,
            );
    final sectionTitle = currentSection?.name ?? 'عام (بدون قسم)';

    // المستوى 2+: داخل فئة لعرض فئاتها الفرعية المتدرجة.
    final activeCategory =
        resolvedChain.isNotEmpty ? resolvedChain.last : null;
    final List<ItemCategory> displayedCategories;
    if (activeCategory != null) {
      displayedCategories = List<ItemCategory>.from(activeCategory.children);
    } else {
      displayedCategories = List<ItemCategory>.from(
        bySection[effectiveSecId] ?? const <ItemCategory>[],
      );
    }
    displayedCategories.sort(
      (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
    );

    final breadcrumb = activeCategory == null
        ? 'الأقسام › $sectionTitle'
        : 'الأقسام › $sectionTitle › ${resolvedChain.map((e) => e.name).join(' › ')}';

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 2, 12, 8),
          child: Row(
            children: [
              IconButton(
                tooltip: activeCategory == null ? 'رجوع للأقسام' : 'رجوع',
                icon: const Icon(Icons.arrow_back_rounded),
                onPressed: () {
                  setState(() {
                    if (_categoryStack.isNotEmpty) {
                      _categoryStack.removeLast();
                    } else {
                      _insideSection = false;
                      _selectedSectionId = null;
                    }
                  });
                },
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      activeCategory?.name ?? sectionTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    Text(
                      breadcrumb,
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
              const SizedBox(width: 6),
              FilledButton.tonalIcon(
                onPressed: () => openItemCategoryForm(
                  context,
                  ref,
                  parentId: activeCategory?.id,
                  sectionId: effectiveSecId ?? activeCategory?.sectionId,
                ),
                icon: const Icon(Icons.add, size: 18),
                label: Text(activeCategory == null ? 'فئة جديدة' : 'فرع جديد'),
              ),
            ],
          ),
        ),
        Expanded(
          child: displayedCategories.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          activeCategory == null
                              ? Icons.folder_open_outlined
                              : Icons.subdirectory_arrow_left_rounded,
                          size: 42,
                          color: AppColors.text3Of(context),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          activeCategory == null
                              ? 'لا توجد فئات في «$sectionTitle» بعد'
                              : 'لا توجد فئات فرعية داخل «${activeCategory.name}»',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          alignment: WrapAlignment.center,
                          children: [
                            FilledButton.icon(
                              onPressed: () => openItemCategoryForm(
                                context,
                                ref,
                                parentId: activeCategory?.id,
                                sectionId: effectiveSecId ??
                                    activeCategory?.sectionId,
                              ),
                              icon: const Icon(Icons.add_circle_outline, size: 18),
                              label: Text(
                                activeCategory == null
                                    ? 'إضافة فئة رئيسية'
                                    : 'إضافة فئة فرعية',
                              ),
                            ),
                            if (activeCategory != null)
                              OutlinedButton.icon(
                                onPressed: () => openItemForm(
                                  context,
                                  ref,
                                  categoryId: activeCategory.id,
                                  sectionId: effectiveSecId ??
                                      activeCategory.sectionId,
                                ),
                                icon: const Icon(Icons.add_box_outlined, size: 18),
                                label: Text(context.tr('إضافة صنف هنا')),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(12, 2, 12, 18),
                  itemCount: displayedCategories.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (ctx, i) {
                    final cat = displayedCategories[i];
                    final catSecId = effectiveSecId ?? cat.sectionId;
                    return _CategoryManagerTile(
                      category: cat,
                      isSubcategory: activeCategory != null,
                      onOpen: cat.id == null
                          ? null
                          : () => setState(() => _categoryStack.add(cat.id!)),
                      onAddItem: () => openItemForm(
                        ctx,
                        ref,
                        categoryId: cat.id,
                        sectionId: catSecId,
                      ),
                      onEdit: () =>
                          openItemCategoryForm(ctx, ref, category: cat),
                      onAddSub: () => openItemCategoryForm(
                        ctx,
                        ref,
                        parentId: cat.id,
                        sectionId: catSecId,
                      ),
                      onMove: () => openMoveCategorySheet(
                        ctx,
                        ref,
                        category: cat,
                        sections: sections,
                        roots: roots,
                      ),
                      onDelete: () => _deleteCategory(cat),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _CategoryManagerTile extends StatelessWidget {
  final ItemCategory category;
  final bool isSubcategory;
  final VoidCallback? onOpen;
  final VoidCallback onAddItem;
  final VoidCallback onEdit;
  final VoidCallback onAddSub;
  final VoidCallback onMove;
  final VoidCallback onDelete;

  const _CategoryManagerTile({
    required this.category,
    required this.isSubcategory,
    required this.onAddItem,
    required this.onEdit,
    required this.onAddSub,
    required this.onMove,
    required this.onDelete,
    this.onOpen,
  });

  @override
  Widget build(BuildContext context) {
    final tone = toneOf(category.colorHex.isNotEmpty ? category.colorHex : '');
    final badgeBg = tone.backgroundOf(context);
    final badgeFg = tone.foregroundOf(context);
    final subLabel = category.hasChildren
        ? '${category.children.length} فئة فرعية • اضغط للفتح'
        : 'بدون فئات فرعية • اضغط للفتح أو إضافة فرع';

    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            onTap: onOpen,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 10, 6),
              child: Row(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: badgeBg,
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Icon(
                      category.iconKey.isNotEmpty
                          ? IconCatalog.of(category.iconKey)
                          : (isSubcategory
                              ? Icons.subdirectory_arrow_left_rounded
                              : Icons.folder_outlined),
                      color: badgeFg,
                      size: 20,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          category.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 14,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: AppColors.text2Of(context),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Icon(
                    Icons.chevron_left_rounded,
                    color: AppColors.text3Of(context),
                  ),
                ],
              ),
            ),
          ),
          Divider(
            height: 1,
            color: AppColors.borderOf(context).withValues(alpha: 0.6),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: context.tr('إضافة صنف هنا'),
                  icon: const Icon(Icons.add_box_outlined, size: 19),
                  onPressed: onAddItem,
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: context.tr('إضافة فئة فرعية'),
                  icon: const Icon(Icons.add_circle_outline, size: 19),
                  onPressed: onAddSub,
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: context.tr('نقل الفئة'),
                  icon: const Icon(Icons.drive_file_move_outlined, size: 19),
                  onPressed: onMove,
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: context.tr('تعديل الاسم'),
                  icon: const Icon(Icons.edit_outlined, size: 19),
                  onPressed: onEdit,
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: context.tr('حذف الفئة'),
                  icon: Icon(
                    Icons.delete_outline,
                    size: 19,
                    color: AppColors.dangerOf(context),
                  ),
                  onPressed: onDelete,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// نافذة نقل / إعادة ربط فئة رئيسية أو فرعية بمرونة كاملة:
/// - نقل فئة رئيسية إلى قسم آخر (مع كافة فئاتها الفرعية وأصنافها).
/// - نقل فئة فرعية إلى فئة رئيسية أو فرعية أخرى، أو ترقيتها إلى فئة رئيسية مستقلة.
/// - تحويل فئة رئيسية إلى فئة فرعية تحت فئة أخرى.
Future<void> openMoveCategorySheet(
  BuildContext context,
  WidgetRef ref, {
  required ItemCategory category,
  required List<Section> sections,
  required List<ItemCategory> roots,
}) async {
  if (category.id == null) return;
  bool asSubcategory = category.parentId != null;
  int? targetSectionId = category.sectionId;
  int? targetParentId = category.parentId;

  // استثناء الفئة نفسها وكل أحفادها من قائمة الآباء المتاحين لمنع الحلقات
  final forbiddenIds = getCategoryAndAllDescendantIds(category.id!, roots);
  final allSorted = sortCategoriesHierarchically(roots);
  final availableParents = allSorted
      .where(
        (e) =>
            e.category.id != null && !forbiddenIds.contains(e.category.id),
      )
      .toList();

  if (asSubcategory &&
      targetParentId == null &&
      availableParents.isNotEmpty) {
    targetParentId = availableParents.first.category.id;
  }

  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setModalState) {
        return _BrandSheet(
          scrollable: true,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.drive_file_move_outlined,
                      color: AppColors.primaryOf(ctx),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'نقل «${category.name}»',
                        style: const TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 15,
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                SegmentedButton<bool>(
                  segments: [
                    ButtonSegment<bool>(
                      value: false,
                      icon: const Icon(Icons.folder_outlined, size: 17),
                      label: Text(ctx.tr('فئة رئيسية في قسم')),
                    ),
                    if (availableParents.isNotEmpty)
                      ButtonSegment<bool>(
                        value: true,
                        icon: const Icon(
                          Icons.subdirectory_arrow_left_rounded,
                          size: 17,
                        ),
                        label: Text(ctx.tr('فئة فرعية داخل فئة')),
                      ),
                  ],
                  selected: <bool>{asSubcategory && availableParents.isNotEmpty},
                  onSelectionChanged: (s) {
                    setModalState(() {
                      asSubcategory = s.first;
                      if (asSubcategory &&
                          targetParentId == null &&
                          availableParents.isNotEmpty) {
                        targetParentId = availableParents.first.category.id;
                      }
                    });
                  },
                ),
                const SizedBox(height: 14),
                if (!asSubcategory) ...[
                  DropdownButtonFormField<int?>(
                    initialValue: sections.any((s) => s.id == targetSectionId)
                        ? targetSectionId
                        : null,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: ctx.tr('القسم الهدف'),
                      prefixIcon: const Icon(Icons.storefront_outlined),
                    ),
                    items: [
                      DropdownMenuItem<int?>(
                        value: null,
                        child: Text(ctx.tr('عام (بدون قسم)')),
                      ),
                      for (final sec in sections)
                        DropdownMenuItem<int?>(
                          value: sec.id,
                          child: Text(sec.name),
                        ),
                    ],
                    onChanged: (v) => setModalState(() => targetSectionId = v),
                  ),
                ] else ...[
                  DropdownButtonFormField<int?>(
                    initialValue: availableParents
                            .any((r) => r.category.id == targetParentId)
                        ? targetParentId
                        : (availableParents.isNotEmpty
                            ? availableParents.first.category.id
                            : null),
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: ctx.tr('الفئة الأب'),
                      prefixIcon: const Icon(Icons.category_outlined),
                    ),
                    items: [
                      for (final entry in availableParents)
                        DropdownMenuItem<int?>(
                          value: entry.category.id,
                          child: Text(
                            entry.pathLabel,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (v) => setModalState(() => targetParentId = v),
                  ),
                ],
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: () => Navigator.pop(ctx, true),
                  icon: const Icon(Icons.check_rounded),
                  label: Text(ctx.tr('تطبيق النقل الآن')),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );

  if (ok == true) {
    try {
      await ref.read(repoProvider).moveCategory(
            categoryId: category.id!,
            targetSectionId: asSubcategory ? null : targetSectionId,
            targetParentId: asSubcategory ? targetParentId : null,
            clearParent: !asSubcategory,
            clearSection: !asSubcategory && targetSectionId == null,
          );
      bump(ref);
      if (context.mounted) {
        showSnack(context, 'تم نقل الفئة «${category.name}» بنجاح');
      }
    } catch (e) {
      if (context.mounted) {
        showSnack(
          context,
          '$e'.replaceFirst('Bad state: ', ''),
          error: true,
        );
      }
    }
  }
}

/// نافذة سريعة ومختصرة لنقل صنف واحد أو عدة أصناف إلى أي قسم أو فئة رئيسية أو فئة فرعية لأي عمق.
Future<bool?> openMoveItemsSheet(
  BuildContext context,
  WidgetRef ref, {
  required List<Item> itemsToMove,
}) async {
  if (itemsToMove.isEmpty) return false;
  final isRestaurant = ref.read(isRestaurantActivityProvider);
  final sections = ref.read(sectionsProvider).valueOrNull ?? const <Section>[];
  final roots =
      ref.read(itemCategoryTreeProvider).valueOrNull ?? const <ItemCategory>[];

  final first = itemsToMove.first;
  int? selectedSecId = first.sectionId;
  int? selectedRootId;
  int? selectedSubId;

  // استنتاج الفئة الرئيسية والفئة الفرعية الحالية للصنف الأول لأي عمق شجري
  final path = getCategoryPath(first.categoryId, roots);
  if (path.isNotEmpty) {
    if (!isRestaurant) {
      selectedRootId = path.first.id;
      if (path.length > 1) {
        selectedSubId = path.last.id;
      }
    }
    for (var i = path.length - 1; i >= 0; i--) {
      if (path[i].sectionId != null) {
        selectedSecId ??= path[i].sectionId;
        break;
      }
    }
  }

  return showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setModalState) {
        final scopedRoots = selectedSecId == null
            ? roots
            : roots
                .where((r) =>
                    r.sectionId == selectedSecId || r.sectionId == null)
                .toList();
        if (selectedRootId != null &&
            !scopedRoots.any((r) => r.id == selectedRootId)) {
          selectedRootId = null;
          selectedSubId = null;
        }
        final activeRoot = scopedRoots.cast<ItemCategory?>().firstWhere(
              (r) => r?.id == selectedRootId,
              orElse: () => null,
            );
        // جمع كل الفروع والأحفاد التابعة للفئة الرئيسية المختارة بمساراتها الكاملة
        final descendantEntries = activeRoot == null
            ? const <HierarchicalCategoryItem>[]
            : sortCategoriesHierarchically(<ItemCategory>[activeRoot])
                .where((e) => e.depth > 0)
                .toList();
        if (selectedSubId != null &&
            !descendantEntries.any((s) => s.category.id == selectedSubId)) {
          selectedSubId = null;
        }

        return _BrandSheet(
          scrollable: true,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.drive_file_move_outlined,
                      color: AppColors.primaryOf(ctx),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        itemsToMove.length == 1
                            ? 'نقل «${first.name}»'
                            : 'نقل ${itemsToMove.length} أصناف',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 15,
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<int?>(
                  initialValue: sections.any((s) => s.id == selectedSecId)
                      ? selectedSecId
                      : null,
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: isRestaurant ? 'القسم' : '1. القسم',
                    prefixIcon: const Icon(Icons.storefront_outlined, size: 19),
                    isDense: true,
                  ),
                  items: [
                    DropdownMenuItem<int?>(
                      value: null,
                      child: Text(isRestaurant ? 'عام (بدون قسم)' : 'عام (كل الأقسام)'),
                    ),
                    for (final sec in sections)
                      DropdownMenuItem<int?>(
                        value: sec.id,
                        child: Text(sec.name),
                      ),
                  ],
                  onChanged: (v) => setModalState(() {
                    selectedSecId = v;
                    selectedRootId = null;
                    selectedSubId = null;
                  }),
                ),
                if (!isRestaurant) ...[
                  const SizedBox(height: 10),
                  DropdownButtonFormField<int?>(
                    initialValue: selectedRootId,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: ctx.tr('2. الفئة الرئيسية'),
                      prefixIcon: const Icon(Icons.folder_outlined, size: 19),
                      isDense: true,
                    ),
                    items: [
                      DropdownMenuItem<int?>(
                        value: null,
                        child: Text(ctx.tr('عام (بدون فئة)')),
                      ),
                      for (final r in scopedRoots)
                        DropdownMenuItem<int?>(
                          value: r.id,
                          child: Text(r.name),
                        ),
                    ],
                    onChanged: (v) => setModalState(() {
                      selectedRootId = v;
                      selectedSubId = null;
                    }),
                  ),
                  if (descendantEntries.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    DropdownButtonFormField<int?>(
                      initialValue: selectedSubId,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: ctx.tr('3. الفئة الفرعية (اختياري)'),
                        prefixIcon: const Icon(
                          Icons.subdirectory_arrow_left_rounded,
                          size: 19,
                        ),
                        isDense: true,
                      ),
                      items: [
                        DropdownMenuItem<int?>(
                          value: null,
                          child: Text('مباشرة داخل «${activeRoot?.name ?? ""}»'),
                        ),
                        for (final entry in descendantEntries)
                          DropdownMenuItem<int?>(
                            value: entry.category.id,
                            child: Text(
                              entry.pathLabel,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: (v) => setModalState(() => selectedSubId = v),
                    ),
                  ],
                ],
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: () async {
                    final ids = itemsToMove
                        .map((e) => e.id)
                        .whereType<int>()
                        .toList();
                    final targetCatId =
                        isRestaurant ? null : (selectedSubId ?? selectedRootId);
                    final count = await ref
                        .read(repoProvider)
                        .moveItemsToHierarchy(
                          itemIds: ids,
                          sectionId: selectedSecId,
                          categoryId: targetCatId,
                        );
                    bump(ref);
                    if (ctx.mounted) {
                      Navigator.pop(ctx, true);
                      showSnack(
                        context,
                        count == 1
                            ? 'تم نقل الصنف بنجاح'
                            : 'تم نقل $count أصناف بنجاح',
                      );
                    }
                  },
                  icon: const Icon(Icons.drive_file_move_outlined, size: 18),
                  label: Text(ctx.tr('نقل الآن')),
                ),
              ],
            ),
          ),
        );
      },
    ),
  );
}


/// نموذج إضافة/تعديل قسم (نافذة حوار وسطية مدمجة).
Future<int?> openSectionForm(
  BuildContext context,
  WidgetRef ref, {
  Section? section,
}) =>
    showDialog<int>(
      context: context,
      builder: (_) => _SectionForm(section: section),
    ).then((id) {
      if (id != null) bump(ref);
      return id;
    });

class _SectionForm extends ConsumerStatefulWidget {
  final Section? section;
  const _SectionForm({this.section});

  @override
  ConsumerState<_SectionForm> createState() => _SectionFormState();
}

class _SectionFormState extends ConsumerState<_SectionForm> {
  late final TextEditingController _name;
  String? _error;
  bool _saving = false;

  /// (2026-09-24) الهوية البصرية للقسم: مفتاح أيقونة + لون كرت.
  late String _iconKey;
  late String _color;

  @override
  void initState() {
    super.initState();
    _name = TextEditingController(text: widget.section?.name ?? '');
    _iconKey = widget.section?.iconKey ?? '';
    _color = widget.section?.colorHex ?? '';
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'اسم القسم مطلوب');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final now = DateTime.now();
      final section = (widget.section ??
              Section(name: name, createdAt: now, updatedAt: now))
          .copyWith(name: name, iconKey: _iconKey, colorHex: _color);
      final id = await ref.read(repoProvider).saveSection(section);
      if (mounted) Navigator.pop(context, id);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = '$e'.replaceFirst('Bad state: ', '');
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => _BrandSheet(
        scrollable: true,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(Icons.add_business_outlined,
                      color: AppColors.primaryOf(context)),
                  const SizedBox(width: 8),
                  Text(
                    widget.section == null ? 'قسم جديد' : 'تعديل القسم',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const Spacer(),
                  IconButton(
                    onPressed: _saving ? null : () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              TextField(
                controller: _name,
                autofocus: true,
                textInputAction: TextInputAction.done,
                decoration: InputDecoration(
                  labelText: context.tr('اسم القسم *'),
                  hintText: context.tr('مثل: إلكترونيات، ملابس، مواد غذائية'),
                  prefixIcon: const Icon(Icons.storefront_outlined),
                  errorText: _error,
                ),
                onSubmitted: (_) => _saving ? null : _save(),
              ),
              const SizedBox(height: 12),
              // (2026-09-24) اختيار الأيقونة واللون مع معاينة فورية.
              _BrandPickers(
                iconKey: _iconKey,
                color: _color,
                onIcon: (k) => setState(() => _iconKey = k),
                onColor: (c) => setState(() => _color = c),
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.primaryOf(context),
                    minimumSize: const Size.fromHeight(48),
                  ),
                  onPressed: _saving ? null : _save,
                  icon: _saving
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.save_outlined),
                  label: Text(
                      widget.section == null ? 'حفظ القسم' : 'حفظ التعديل'),
                ),
              ),
            ],
          ),
        ),
      );
}


/// بطاقة الصنف في نمط القائمة التفصيلي.
class _ItemTile extends ConsumerWidget {
  final Item item;
  final String badge;
  final bool selectionMode;
  final bool selected;
  final VoidCallback? onToggleSelect;

  const _ItemTile({
    required this.item,
    this.badge = '',
    this.selectionMode = false,
    this.selected = false,
    this.onToggleSelect,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final isNeg = item.quantity < 0;
    final warn = isNeg
        ? AppColors.dangerOf(context)
        : (item.out
            ? AppColors.dangerOf(context)
            : (item.low
                ? AppColors.accentOf(context)
                : AppColors.greenOf(context)));
    final warnText = isNeg
        ? 'متوفر ${Fmt.qty(item.quantity)}'
        : (item.out ? 'نفد' : (item.low ? 'قارب النفاد' : 'متوفر'));

    final isOwner = ref.watch(isOwnerProvider).valueOrNull ?? true;
    final wsMode =
        ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final me = ref.watch(currentUserProvider).valueOrNull;
    final devRole = ref.watch(deviceRoleProvider).valueOrNull?.role;
    final canEditItems = !isRestrictedWorkspaceMember(
      workspaceMode: wsMode,
      isOwner: isOwner,
      user: me,
      deviceRole: devRole,
    );

    return Card(
      margin: const EdgeInsets.only(bottom: 9),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: selected
            ? BorderSide(color: AppColors.primaryOf(context), width: 1.8)
            : BorderSide.none,
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: selectionMode
            ? onToggleSelect
            : canEditItems
                ? () => openItemForm(context, ref, item: item)
                : () => _itemQuickMenu(context, ref, item),
        onLongPress: canEditItems ? onToggleSelect : null,
        child: Padding(
          padding: const EdgeInsets.all(11),
          child: Row(
            children: [
              if (selectionMode) ...[
                Checkbox(
                  value: selected,
                  onChanged: (_) => onToggleSelect?.call(),
                ),
                const SizedBox(width: 4),
              ],
              if (isRestaurant)
                Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    color: AppColors.primarySoftOf(context),
                    borderRadius: BorderRadius.circular(13),
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    Icons.restaurant_menu_rounded,
                    size: 22,
                    color: AppColors.primaryOf(context),
                  ),
                )
              else if (!selectionMode && PosItemTile.hasDisplayableImage(item))
                InkWell(
                  borderRadius: BorderRadius.circular(_Thumb.radius),
                  onTap: () {
                    HapticFeedback.lightImpact();
                    showPosItemImagePreviewDialog(context, item: item);
                  },
                  child: _Thumb(image: item.image),
                )
              else
                _Thumb(image: item.image),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Wrap(
                      spacing: 6,
                      runSpacing: 3,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (!isRestaurant && item.sku.isNotEmpty)
                          _Meta(
                            icon: Icons.qr_code_2_rounded,
                            text: item.sku,
                          ),
                        if (badge.isNotEmpty)
                          _Meta(
                            icon: Icons.sell_outlined,
                            text: badge,
                          ),
                        if (!isRestaurant)
                          _Meta(icon: Icons.straighten, text: item.unit),
                        if (!isRestaurant &&
                            item.hasExpiry &&
                            (item.isExpired || item.isExpiringSoon()))
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1.5,
                            ),
                            decoration: BoxDecoration(
                              color: item.isExpired
                                  ? AppColors.dangerSoftOf(context)
                                  : AppColors.accentSoftOf(context),
                              borderRadius: BorderRadius.circular(99),
                            ),
                            child: Text(
                              item.isExpired
                                  ? 'منتهي ${item.expiryDate}'
                                  : 'ينتهي ${item.expiryDate}',
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w800,
                                color: item.isExpired
                                    ? AppColors.dangerOf(context)
                                    : AppColors.accentOf(context),
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 7),
                    Builder(
                      builder: (context) {
                        final isOwner =
                            ref.watch(isOwnerProvider).valueOrNull ??
                                true;
                        final workspaceMode =
                            ref.watch(workspaceModeProvider).valueOrNull ??
                                'standalone';
                        final currentUser =
                            ref.watch(currentUserProvider).valueOrNull;
                        final canSeeCost =
                            (workspaceMode == 'standalone' || isOwner) &&
                            (currentUser == null ||
                                currentUser.role == UserRole.admin ||
                                currentUser.role == UserRole.agent);
                        return Wrap(
                          spacing: 12,
                          runSpacing: 2,
                          children: [
                            if (canSeeCost && !isRestaurant)
                              _Price(
                                label: 'شراء',
                                value: Fmt.money(item.buyPrice, 0),
                                color: AppColors.infoOf(context),
                              ),
                            _Price(
                              label: isRestaurant ? 'السعر' : 'بيع',
                              value: Fmt.money(item.sellPrice, 0),
                              color: AppColors.greenOf(context),
                            ),
                          ],
                        );
                      },
                    ),
                  ],
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  if (!isRestaurant) ...[
                    Pill(warnText, color: warn),
                    const SizedBox(height: 8),
                    Text(
                      Fmt.qty(item.quantity),
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w900,
                        color: isNeg ? const Color(0xFFDC2626) : warn,
                      ),
                    ),
                    if (item.minQuantity > 0)
                      Text(
                        'حد ${Fmt.money(item.minQuantity, 0)}',
                        style: TextStyle(
                          fontSize: 10.5,
                          color: AppColors.text3Of(context),
                        ),
                      ),
                  ],
                  if (canEditItems) ...[
                    const SizedBox(height: 4),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.all(3),
                          constraints: const BoxConstraints(
                            minWidth: 28,
                            minHeight: 28,
                          ),
                          tooltip: isRestaurant
                              ? 'نقل إلى قسم'
                              : 'نقل إلى قسم / فئة',
                          onPressed: () => openMoveItemsSheet(
                            context,
                            ref,
                            itemsToMove: <Item>[item],
                          ),
                          icon: Icon(
                            Icons.drive_file_move_outlined,
                            size: 18,
                            color: AppColors.primaryOf(context),
                          ),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.all(3),
                          constraints: const BoxConstraints(
                            minWidth: 28,
                            minHeight: 28,
                          ),
                          tooltip: context.tr('تعديل الصنف'),
                          onPressed: () => openItemForm(context, ref, item: item),
                          icon: Icon(Icons.edit_outlined,
                              size: 18, color: AppColors.primaryOf(context)),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.all(3),
                          constraints: const BoxConstraints(
                            minWidth: 28,
                            minHeight: 28,
                          ),
                          tooltip: context.tr('حذف الصنف'),
                          onPressed: () async {
                            final container = ProviderScope.containerOf(
                              context,
                              listen: false,
                            );
                            final ok = await confirmDialog(
                              context,
                              title: 'حذف الصنف',
                              message: 'سيُنقل «${item.name}» إلى سلة المهملات '
                                  'ويمكن استرجاعه.',
                            );
                            if (!ok || item.id == null) return;
                            final repo = ref.read(repoProvider);
                            await repo.deleteItem(item.id!);
                            final trashId = await repo.latestTrashIdForStore(
                              'items',
                            );
                            container.read(refreshProvider.notifier).state++;
                            if (context.mounted) {
                              if (trashId != null) {
                                showUndoDeleteSnack(
                                  context,
                                  message: 'نُقل الصنف إلى سلة المهملات',
                                  onUndo: () async {
                                    await repo.restoreFromTrash(trashId);
                                    container
                                        .read(refreshProvider.notifier)
                                        .state++;
                                  },
                                );
                              } else {
                                showSnack(
                                  context,
                                  'نُقل الصنف إلى سلة المهملات',
                                );
                              }
                            }
                          },
                          icon: Icon(Icons.delete_outline,
                              size: 18, color: AppColors.dangerOf(context)),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// بطاقة الصنف في نمط الشبكة.
class _ItemGridCard extends ConsumerWidget {
  final Item item;
  final String badge;
  final bool selectionMode;
  final bool selected;
  final VoidCallback? onToggleSelect;
  final VoidCallback? onStartSelect;

  const _ItemGridCard({
    required this.item,
    this.badge = '',
    this.selectionMode = false,
    this.selected = false,
    this.onToggleSelect,
    this.onStartSelect,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final isNeg = item.quantity < 0;
    final isOut = item.quantity <= 0;
    final isLow = item.minQuantity > 0 && item.quantity <= item.minQuantity;
    final status = isNeg
        ? ('متوفر ${Fmt.qty(item.quantity)}', AppColors.dangerOf(context))
        : (isOut
            ? ('نفد', AppColors.dangerOf(context))
            : (isLow
                ? ('قليل', AppColors.accentOf(context))
                : ('متوفر', AppColors.greenOf(context))));
    final scheme = Theme.of(context).colorScheme;
    final isOwner = ref.watch(isOwnerProvider).valueOrNull ?? true;
    final wsMode =
        ref.watch(workspaceModeProvider).valueOrNull ?? 'standalone';
    final me = ref.watch(currentUserProvider).valueOrNull;
    final devRole = ref.watch(deviceRoleProvider).valueOrNull?.role;
    final canEditItems = !isRestrictedWorkspaceMember(
      workspaceMode: wsMode,
      isOwner: isOwner,
      user: me,
      deviceRole: devRole,
    );

    if (isRestaurant) {
      return Container(
        decoration: BoxDecoration(
          color: AppColors.surfaceOf(context),
          borderRadius: BorderRadius.circular(AppRadius.card),
          boxShadow: AppShadows.card(scheme),
          border: selected
              ? Border.all(color: AppColors.primaryOf(context), width: 2)
              : Border.all(color: AppColors.borderOf(context)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: selectionMode
              ? onToggleSelect
              : canEditItems
                  ? () => openItemForm(context, ref, item: item)
                  : () => _itemQuickMenu(context, ref, item),
          onLongPress: canEditItems ? onStartSelect : null,
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    if (selectionMode)
                      Icon(
                        selected
                            ? Icons.check_circle_rounded
                            : Icons.circle_outlined,
                        size: 18,
                        color: selected
                            ? AppColors.primaryOf(context)
                            : AppColors.text3Of(context),
                      )
                    else
                      InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: () => _itemQuickMenu(context, ref, item),
                        child: Padding(
                          padding: const EdgeInsets.all(2),
                          child: Icon(
                            Icons.more_vert,
                            size: 16,
                            color: AppColors.text2Of(context),
                          ),
                        ),
                      ),
                    const Spacer(),
                    if (badge.isNotEmpty)
                      Flexible(
                        child: Text(
                          badge,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                            color: AppColors.text3Of(context),
                          ),
                        ),
                      ),
                  ],
                ),
                const Spacer(),
                Text(
                  item.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 13,
                    height: 1.2,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const Spacer(),
                Text(
                  Fmt.money(item.sellPrice, 0),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w900,
                    color: AppColors.greenOf(context),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      decoration: BoxDecoration(
        color: AppColors.surfaceOf(context),
        borderRadius: BorderRadius.circular(AppRadius.card),
        boxShadow: AppShadows.card(scheme),
        border: selected
            ? Border.all(color: AppColors.primaryOf(context), width: 2)
            : null,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: selectionMode
            ? onToggleSelect
            : canEditItems
                ? () => openItemForm(context, ref, item: item)
                : () => _itemQuickMenu(context, ref, item),
        onLongPress: canEditItems ? onStartSelect : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // صورة الصنف في الصدر العلوي بحجم بارز وواضح + قائمة الخيارات السريعة.
            Expanded(
              flex: 7,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _ItemThumb(image: item.image),
                  PositionedDirectional(
                    top: 6,
                    start: 6,
                    child: selectionMode
                        ? Container(
                            width: 24,
                            height: 24,
                            decoration: BoxDecoration(
                              color: selected
                                  ? AppColors.primaryOf(context)
                                  : AppColors.surfaceOf(context)
                                      .withValues(alpha: 0.92),
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              selected
                                  ? Icons.check_rounded
                                  : Icons.circle_outlined,
                              size: 16,
                              color: selected
                                  ? Colors.white
                                  : AppColors.text3Of(context),
                            ),
                          )
                        : Material(
                            color: AppColors.surfaceOf(context)
                                .withValues(alpha: .92),
                            shape: const CircleBorder(),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              onTap: () => _itemQuickMenu(context, ref, item),
                              child: SizedBox(
                                width: 25,
                                height: 25,
                                child: Icon(
                                  Icons.more_vert,
                                  size: 14,
                                  color: AppColors.text2Of(context),
                                ),
                              ),
                            ),
                          ),
                  ),
                  PositionedDirectional(
                    top: 6,
                    end: 6,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 5, vertical: 2),
                      decoration: BoxDecoration(
                        color: status.$2.withValues(alpha: .14),
                        borderRadius: BorderRadius.circular(AppRadius.pill),
                      ),
                      child: Text(
                        status.$1,
                        style: TextStyle(
                          color: status.$2,
                          fontSize: 8.5,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(7, 4, 7, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 11.5,
                      height: 1.15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    isNeg
                        ? 'متوفر ${Fmt.qty(item.quantity)} ${item.unit}'
                        : '${Fmt.qty(item.quantity)} ${item.unit}',
                    style: TextStyle(
                      fontSize: 9.5,
                      fontWeight: isNeg ? FontWeight.w800 : FontWeight.normal,
                      color: isNeg
                          ? const Color(0xFFDC2626)
                          : AppColors.text3Of(context),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      Expanded(
                        child: FittedBox(
                          alignment: AlignmentDirectional.centerStart,
                          fit: BoxFit.scaleDown,
                          child: Text(
                            Fmt.money(item.sellPrice, 0),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w900,
                              color: isOut
                                  ? AppColors.dangerOf(context)
                                  : AppColors.greenOf(context),
                            ),
                          ),
                        ),
                      ),
                      if (badge.isNotEmpty) ...[
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            badge,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10,
                              color: AppColors.text3Of(context),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// قائمة الخيارات السريعة لبطاقة الصنف في المخزون.
void _itemQuickMenu(BuildContext context, WidgetRef ref, Item item) {
  final isRestaurant = ref.read(isRestaurantActivityProvider);
  final isOwner = ref.read(isOwnerProvider).valueOrNull ?? true;
  final wsMode = ref.read(workspaceModeProvider).valueOrNull ?? 'standalone';
  final me = ref.read(currentUserProvider).valueOrNull;
  final devRole = ref.read(deviceRoleProvider).valueOrNull?.role;
  final canEditItems = !isRestrictedWorkspaceMember(
    workspaceMode: wsMode,
    isOwner: isOwner,
    user: me,
    deviceRole: devRole,
  );
  showModalBottomSheet<void>(
    context: context,
    backgroundColor: Colors.transparent,
    builder: (ctx) => Container(
      decoration: BoxDecoration(
        color: AppColors.surfaceOf(ctx),
        borderRadius: AppRadius.sheetTop,
      ),
      child: SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            Container(
              width: 44,
              height: 4,
              decoration: BoxDecoration(
                color: AppColors.borderOf(ctx),
                borderRadius: BorderRadius.circular(99),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      item.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                          fontWeight: FontWeight.w800, fontSize: 15),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ],
              ),
            ),
            if (!isRestaurant && PosItemTile.hasDisplayableImage(item))
              ListTile(
                leading: Icon(Icons.zoom_in_rounded,
                    color: AppColors.primaryOf(ctx)),
                title: Text(context.tr('معاينة الصورة')),
                onTap: () {
                  Navigator.pop(ctx);
                  showPosItemImagePreviewDialog(context, item: item);
                },
              ),
            if (canEditItems) ...[
              ListTile(
                leading: Icon(Icons.edit_outlined,
                    color: AppColors.primaryOf(ctx)),
                title: Text(context.tr('تعديل المنتج')),
                onTap: () {
                  Navigator.pop(ctx);
                  openItemForm(context, ref, item: item);
                },
              ),
              ListTile(
                leading: Icon(Icons.drive_file_move_outlined,
                    color: AppColors.primaryOf(ctx)),
                title: Text(isRestaurant ? 'نقل إلى قسم' : 'نقل إلى قسم / فئة'),
                onTap: () {
                  Navigator.pop(ctx);
                  openMoveItemsSheet(context, ref, itemsToMove: <Item>[item]);
                },
              ),
            ],
            ListTile(
              leading: Icon(Icons.add_shopping_cart_outlined,
                  color: AppColors.greenOf(ctx)),
              title: Text(context.tr('إضافة إلى سلة البيع')),
              onTap: () {
                Navigator.pop(ctx);
                // (قانون المخزون) منع السالب: تُمرَّر سياسة النفاد صراحةً.
                final st = ref.read(settingsProvider).valueOrNull ?? const {};
                final allowNegative =
                    (st['allowNegativeStock'] == '1') || isRestaurant;
                final ok = ref
                    .read(posDraftProvider.notifier)
                    .addItem(item, allowNegative: allowNegative);
                showSnack(
                  context,
                  ok ? 'أُضيف للسلة: ${item.name}' : 'الكمية المتاحة لا تكفي',
                  error: !ok,
                );
              },
            ),
            if (!isRestaurant)
              ListTile(
                leading: Icon(Icons.history_rounded,
                    color: AppColors.accentOf(ctx)),
                title: Text(context.tr('تتبع حركات الصنف')),
                onTap: () {
                  Navigator.pop(ctx);
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => ItemStockHistoryScreen(
                        itemId: item.id ?? 0,
                        itemName: item.name,
                        currentQty: item.quantity,
                        unit: item.unit,
                      ),
                    ),
                  );
                },
              ),
            if (canEditItems)
              ListTile(
                leading: Icon(
                  Icons.delete_outline,
                  color: AppColors.dangerOf(ctx),
                ),
                title: Text(
                  ctx.tr('حذف الصنف'),
                  style: TextStyle(
                    color: AppColors.dangerOf(ctx),
                    fontWeight: FontWeight.w700,
                  ),
                ),
                onTap: () async {
                  final container = ProviderScope.containerOf(
                    context,
                    listen: false,
                  );
                  Navigator.pop(ctx);
                  final ok = await confirmDialog(
                    context,
                    title: 'حذف الصنف',
                    message: 'سيُنقل «${item.name}» إلى سلة المهملات '
                        'ويمكن استرجاعه.',
                    confirmText: 'حذف الصنف',
                    danger: true,
                  );
                  if (!ok || item.id == null) return;
                  final repo = ref.read(repoProvider);
                  await repo.deleteItem(item.id!);
                  final trashId = await repo.latestTrashIdForStore('items');
                  container.read(refreshProvider.notifier).state++;
                  if (context.mounted) {
                    if (trashId != null) {
                      showUndoDeleteSnack(
                        context,
                        message: 'نُقل الصنف إلى سلة المهملات',
                        onUndo: () async {
                          await repo.restoreFromTrash(trashId);
                          container.read(refreshProvider.notifier).state++;
                        },
                      );
                    } else {
                      showSnack(context, 'نُقل الصنف إلى سلة المهملات');
                    }
                  }
                },
              ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    ),
  );
}


class _Meta extends StatelessWidget {
  final IconData icon;
  final String text;
  const _Meta({required this.icon, required this.text});

  @override
  Widget build(BuildContext context) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: AppColors.text3Of(context)),
          const SizedBox(width: 3),
          // (2026-09-24) سقف عرض + علامة حذف: بطاقات المخزون الضيقة
          // (171px على هاتف 360) لم تعد تفيض بنصّ القسم/الوحدة الطويل.
          Flexible(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 112),
              child: Text(
                text,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  color: AppColors.text2Of(context),
                ),
              ),
            ),
          ),
        ],
      );
}

class _Price extends StatelessWidget {
  final String label;
  final String value;
  final Color color;
  const _Price({required this.label, required this.value, required this.color});

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label,
              style:
                  TextStyle(fontSize: 10.5, color: AppColors.text3Of(context))),
          Text(
            value,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w800,
              color: color,
            ),
          ),
        ],
      );
}

/// يفتح نموذج إضافة/تعديل فئة (نافذة حوار وسطية مدمجة مع تحديد الفئة الأب لشجرة الفئات).
/// [parentId] يُعيَّن ابتداءً عند الإضافة من داخل فئة معيّنة.
Future<int?> openItemCategoryForm(
  BuildContext context,
  WidgetRef ref, {
  ItemCategory? category,
  int? parentId,
  int? sectionId,
}) =>
    showDialog<int>(
      context: context,
      builder: (_) => _ItemCategoryForm(
        category: category,
        presetParentId: parentId,
        presetSectionId: sectionId,
      ),
    ).then((id) {
      if (id != null) bump(ref);
      return id;
    });

class _ItemCategoryForm extends ConsumerStatefulWidget {
  final ItemCategory? category;

  /// (2026-09-22) فئة أب مبدئية عند الإضافة من داخل فئة.
  final int? presetParentId;

  /// (2026-09-22) قسم مبدئي عند الإضافة من شريط قسم محدد.
  final int? presetSectionId;

  const _ItemCategoryForm(
      {this.category, this.presetParentId, this.presetSectionId});

  @override
  ConsumerState<_ItemCategoryForm> createState() => _ItemCategoryFormState();
}

class _ItemCategoryFormState extends ConsumerState<_ItemCategoryForm> {
  late final TextEditingController _name;
  int? _parentId;
  int? _sectionId;
  String? _error;
  bool _saving = false;

  /// (2026-09-24) الهوية البصرية للفئة: مفتاح أيقونة + لون كرت.
  late String _iconKey;
  late String _color;

  @override
  void initState() {
    super.initState();
    _name = TextEditingController(text: widget.category?.name ?? '');
    _parentId = widget.category?.parentId ?? widget.presetParentId;
    _sectionId = widget.category?.sectionId ?? widget.presetSectionId;
    _iconKey = widget.category?.iconKey ?? '';
    _color = widget.category?.colorHex ?? '';
  }

  /// الفئات الممنوع اختيارها كأب: الفئة نفسها وكل سلالتها (منع الدوران).
  Set<int> _forbidden(List<ItemCategory> all) {
    final self = widget.category?.id;
    if (self == null) return const <int>{};
    final childrenOf = <int, List<int>>{};
    for (final c in all) {
      final p = c.parentId;
      if (p != null && c.id != null) {
        childrenOf.putIfAbsent(p, () => <int>[]).add(c.id!);
      }
    }
    final banned = <int>{self};
    final queue = <int>[self];
    while (queue.isNotEmpty) {
      final cur = queue.removeLast();
      for (final child in childrenOf[cur] ?? const <int>[]) {
        if (banned.add(child)) queue.add(child);
      }
    }
    return banned;
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'اسم الفئة مطلوب');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final now = DateTime.now();
      final category = (widget.category ??
              ItemCategory(name: name, createdAt: now, updatedAt: now))
          .copyWith(
        name: name,
        parentId: _parentId,
        sectionId: _sectionId,
        iconKey: _iconKey,
        colorHex: _color,
      );
      final id = await ref.read(repoProvider).saveItemCategory(category);
      if (mounted) Navigator.pop(context, id);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = '$e'.replaceFirst('Bad state: ', '');
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => _BrandSheet(
        scrollable: true,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(Icons.folder_outlined,
                      color: AppColors.primaryOf(context)),
                  const SizedBox(width: 8),
                  Text(
                    widget.category == null ? 'إضافة فئة جديدة' : 'تعديل الفئة',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const Spacer(),
                  IconButton(
                    onPressed: _saving ? null : () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _name,
                autofocus: true,
                textInputAction: TextInputAction.done,
                decoration: InputDecoration(
                  labelText: context.tr('اسم الفئة *'),
                  hintText: context.tr('مثل: المواد الغذائية أو الأجهزة'),
                  prefixIcon: const Icon(Icons.category_outlined),
                  errorText: _error,
                ),
                onSubmitted: (_) => _saving ? null : _save(),
              ),
              const SizedBox(height: 12),
              // (2026-09-24) اختيار الأيقونة واللون مع معاينة فورية.
              _BrandPickers(
                iconKey: _iconKey,
                color: _color,
                onIcon: (k) => setState(() => _iconKey = k),
                onColor: (c) => setState(() => _color = c),
              ),
              const SizedBox(height: 12),
              // (2026-09-22) القسم: «عام» يعني بلا قسم.
              Consumer(
                builder: (ctx, rref, _) {
                  final secs =
                      rref.watch(sectionsProvider).valueOrNull ?? const [];
                  return DropdownButtonFormField<int?>(
                    initialValue: _sectionId,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: ctx.tr('القسم'),
                      hintText: ctx.tr('عام (بدون قسم)'),
                      prefixIcon: const Icon(Icons.storefront_outlined),
                      isDense: true,
                    ),
                    items: [
                      DropdownMenuItem<int?>(
                        value: null,
                        child: Text(ctx.tr('عام (بدون قسم)')),
                      ),
                      for (final sec in secs)
                        DropdownMenuItem<int?>(
                          value: sec.id,
                          child: Text(sec.name,
                              overflow: TextOverflow.ellipsis),
                        ),
                    ],
                    onChanged:
                        _saving ? null : (v) => setState(() => _sectionId = v),
                  );
                },
              ),
              const SizedBox(height: 12),
              // (2026-09-22 / 3.98.41) اختيار الفئة الأب: يعرض الشجرة الكاملة بمساراتها الواضحة.
              Consumer(
                builder: (ctx, rref, _) {
                  final all = rref.watch(itemCategoriesProvider).valueOrNull ??
                      const [];
                  final banned = _forbidden(all);
                  final sortedOptions = sortCategoriesHierarchically(all)
                      .where(
                        (e) =>
                            e.category.id != null &&
                            !banned.contains(e.category.id),
                      )
                      .toList();
                  final valid = _parentId != null && banned.contains(_parentId)
                      ? null
                      : _parentId;
                  return DropdownButtonFormField<int?>(
                    initialValue: valid,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: ctx.tr('الفئة الأب'),
                      hintText: ctx.tr('فئة رئيسية (بدون أب)'),
                      prefixIcon: const Icon(Icons.account_tree_outlined),
                      isDense: true,
                    ),
                    items: [
                      DropdownMenuItem<int?>(
                        value: null,
                        child: Text(ctx.tr('فئة رئيسية (بدون أب)')),
                      ),
                      for (final entry in sortedOptions)
                        DropdownMenuItem<int?>(
                          value: entry.category.id,
                          child: Text(
                            entry.pathLabel,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged:
                        _saving ? null : (v) => setState(() => _parentId = v),
                  );
                },
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: _saving ? null : _save,
                  icon: _saving
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.save_outlined),
                  label: Text(
                    widget.category == null ? 'حفظ الفئة' : 'حفظ التعديل',
                  ),
                ),
              ),
            ],
          ),
        ),
      );
}

// ==================== نموذج الصنف ====================

Future<void> openItemForm(
  BuildContext context,
  WidgetRef ref, {
  Item? item,
  int? categoryId,
  int? sectionId,
}) {
  if (item != null) {
    final isOwner = ref.read(isOwnerProvider).valueOrNull ?? true;
    final wsMode = ref.read(workspaceModeProvider).valueOrNull ?? 'standalone';
    final me = ref.read(currentUserProvider).valueOrNull;
    final devRole = ref.read(deviceRoleProvider).valueOrNull?.role;
    if (isRestrictedWorkspaceMember(
      workspaceMode: wsMode,
      isOwner: isOwner,
      user: me,
      deviceRole: devRole,
    )) {
      showSnack(
        context,
        'التعديل على الأصناف القائمة متاح للمدير فقط — أضف الكميات الجديدة عبر المشتريات',
        error: true,
      );
      return Future<void>.value();
    }
  }
  Item? switchToExisting;
  return showDialog<void>(
    context: context,
    builder: (_) => _ItemForm(
      item: item,
      presetCategoryId: categoryId,
      presetSectionId: sectionId,
      onSelectExisting: (existing) => switchToExisting = existing,
    ),
  ).then((_) {
    bump(ref);
    final next = switchToExisting;
    if (next != null && context.mounted) {
      unawaited(openItemForm(context, ref, item: next));
    }
  });
}

/// يفتح نموذج صنف جديد بصيغة مسودة مؤقتة لشاشة المشتريات دون حفظه في قاعدة البيانات
/// إلا بعد تأكيد وحفظ فاتورة المشتريات نهائياً.
Future<Item?> openDraftItemForm(
  BuildContext context,
  WidgetRef ref, {
  int? categoryId,
  int? sectionId,
}) {
  return showDialog<Item?>(
    context: context,
    builder: (_) => _ItemForm(
      presetCategoryId: categoryId,
      presetSectionId: sectionId,
      draftOnly: true,
    ),
  );
}

class _UnitRowControllers {
  final TextEditingController nameCtrl;
  final TextEditingController factorCtrl;
  final TextEditingController priceCtrl;
  final TextEditingController barcodeCtrl;

  _UnitRowControllers({
    String name = '',
    String factor = '',
    String price = '',
    String barcode = '',
  })  : nameCtrl = TextEditingController(text: name),
        factorCtrl = TextEditingController(text: factor),
        priceCtrl = TextEditingController(text: price),
        barcodeCtrl = TextEditingController(text: barcode);

  void dispose() {
    nameCtrl.dispose();
    factorCtrl.dispose();
    priceCtrl.dispose();
    barcodeCtrl.dispose();
  }
}

class _ItemForm extends ConsumerStatefulWidget {
  final Item? item;
  final int? presetSectionId;
  final int? presetCategoryId;
  final bool draftOnly;
  final ValueChanged<Item>? onSelectExisting;
  const _ItemForm({
    this.item,
    this.presetCategoryId,
    this.presetSectionId,
    this.draftOnly = false,
    this.onSelectExisting,
  });

  @override
  ConsumerState<_ItemForm> createState() => _ItemFormState();
}

class _ItemFormState extends ConsumerState<_ItemForm> {
  late final TextEditingController _name;
  late final TextEditingController _sku;
  late final TextEditingController _unit;
  late final TextEditingController _buy;
  late final TextEditingController _sell;
  late final TextEditingController _qty;
  late final TextEditingController _min;
  late final TextEditingController _notes;
  final List<_UnitRowControllers> _unitRows = <_UnitRowControllers>[];
  int? _categoryId;
  int? _sectionId;
  String? _image;
  String _expiryDate = '';
  bool _isElectronicsActivity = false;
  int? _nextPlu;
  bool _includeInShortages = true;
  bool _saving = false;
  String? _error;
  String? _skuError;
  String? _categoryError;

  @override
  void initState() {
    super.initState();
    final i = widget.item;
    _categoryId = widget.presetCategoryId ?? i?.categoryId;
    _sectionId = widget.presetSectionId ?? i?.sectionId;
    _image = i?.image ?? '';
    _expiryDate = i?.expiryDate ?? '';
    unawaited(_loadElectronicsActivityFlag());
    _includeInShortages = !(i?.excludeFromShortages ?? false);
    _name = TextEditingController(text: i?.name ?? '');
    _sku = TextEditingController(text: i?.sku ?? '');
    _unit = TextEditingController(text: i?.unit ?? 'حبة');
    _buy = TextEditingController(text: i == null ? '' : _fmtNum(i.buyPrice));
    _sell = TextEditingController(text: i == null ? '' : _fmtNum(i.sellPrice));
    _qty = TextEditingController(text: i == null ? '' : _n(i.quantity));
    _min = TextEditingController(text: i == null ? '' : _n(i.minQuantity));
    _notes = TextEditingController(text: i?.notes ?? '');
    for (final u in (i?.units ?? const <ItemUnit>[])) {
      _unitRows.add(
        _UnitRowControllers(
          name: u.name,
          factor: _n(u.normalizedFactor),
          price: _fmtNum(u.sellPrice),
          barcode: u.barcode,
        ),
      );
    }
    for (final c in [_buy, _sell]) {
      c.addListener(() => setState(() {}));
    }
    if (i?.plu == null) {
      unawaited(_loadNextPlu());
    }
  }

  Future<void> _loadNextPlu() async {
    try {
      final n = await ref.read(repoProvider).nextItemPlu();
      if (mounted) setState(() => _nextPlu = n);
    } catch (_) {}
  }

  static String _n(double v) =>
      v == 0 ? '' : (v == v.roundToDouble() ? v.toInt().toString() : '$v');

  static String _fmtNum(double v) {
    if (v == 0) return '';
    final raw = v == v.roundToDouble() ? v.toInt().toString() : '$v';
    return const ThousandsFormatter()
        .formatEditUpdate(
          TextEditingValue.empty,
          TextEditingValue(text: raw),
        )
        .text;
  }

  @override
  void dispose() {
    for (final c in [_name, _sku, _unit, _buy, _sell, _qty, _min, _notes]) {
      c.dispose();
    }
    for (final row in _unitRows) {
      row.dispose();
    }
    super.dispose();
  }

  void _addUnitRow() {
    setState(() {
      _unitRows.add(_UnitRowControllers());
    });
  }

  void _removeUnitRow(int index) {
    if (index < 0 || index >= _unitRows.length) return;
    final removed = _unitRows[index];
    setState(() {
      _unitRows.removeAt(index);
    });
    removed.dispose();
  }

  Future<void> _generateUnitBarcode(int index) async {
    if (index < 0 || index >= _unitRows.length) return;
    final localUsed = <String>{
      if (_sku.text.trim().isNotEmpty) _sku.text.trim().toLowerCase(),
      for (var k = 0; k < _unitRows.length; k++)
        if (k != index && _unitRows[k].barcodeCtrl.text.trim().isNotEmpty)
          _unitRows[k].barcodeCtrl.text.trim().toLowerCase(),
    };
    var code = await ref
        .read(repoProvider)
        .generateUniqueItemBarcode();
    var tries = 0;
    while (localUsed.contains(code.toLowerCase()) && tries < 20) {
      tries++;
      final ms = (DateTime.now().microsecondsSinceEpoch + index * 37 + tries)
          .toString()
          .padLeft(8, '0');
      code = '63${ms.substring(ms.length - 10)}';
    }
    if (!mounted || index >= _unitRows.length) return;
    setState(() {
      _unitRows[index].barcodeCtrl.text = code;
      _error = null;
    });
  }

  double get _buyV => Fmt.parseAmount(_buy.text) ?? 0;
  double get _sellV => Fmt.parseAmount(_sell.text) ?? 0;

  Future<void> _addSection() async {
    final id = await openSectionForm(context, ref);
    if (mounted && id != null) {
      setState(() {
        _sectionId = id;
        _categoryId = null;
      });
    }
  }

  Future<void> _addCategory() async {
    final id = await openItemCategoryForm(
      context,
      ref,
      sectionId: _sectionId == kGeneralSectionId ? null : _sectionId,
      parentId: _categoryId,
    );
    if (mounted && id != null) setState(() => _categoryId = id);
  }

  void _generateAutoBarcode() {
    final now = DateTime.now();
    final base =
        '62${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}${now.millisecondsSinceEpoch.toString().substring(7)}';
    setState(() {
      _sku.text = base.substring(0, 12);
      _skuError = null;
    });
  }

  List<RankedItemNameMatch<Item>> _matchSimilarActiveItems(
    List<Item> activeItems,
  ) {
    final selfId = widget.item?.id;
    return rankSimilarItemNames<Item>(
      query: _name.text,
      candidates: activeItems,
      nameOf: (it) => it.name,
      shouldInclude: (it) =>
          !it.isDeleted && !it.archived && (selfId == null || it.id != selfId),
      limit: 5,
    );
  }

  Future<bool> _confirmSaveDespiteExactDuplicate(Item existing) async {
    final proceed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            Icon(Icons.warning_amber_rounded, color: AppColors.accentOf(ctx)),
            const SizedBox(width: 8),
            const Expanded(child: Text('تنبيه: الصنف مسجّل مسبقاً')),
          ],
        ),
        content: Text(
          'يوجد صنف نشط مطابق باسم «${existing.name}» '
          '(الكمية: ${Fmt.qty(existing.quantity)}، السعر: ${Fmt.money(existing.sellPrice)}).\n\n'
          'هل تريد إنشاء صنف جديد منفصل، أم إلغاء الحفظ ومراجعة الصنف الموجود؟',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('مراجعة الصنف الموجود'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('حفظ كصنف منفصل'),
          ),
        ],
      ),
    );
    return proceed == true;
  }

  Future<void> _save() async {
    final isRestaurant = ref.read(isRestaurantActivityProvider);
    final supportsMultiUnit =
        !isRestaurant && ref.read(supportsMultiUnitProvider);
    // (3.98.39) الحقول الإجبارية أربعة فقط: الاسم، سعر الشراء، سعر البيع،
    // الكمية. الباركود/الفئة/الوحدة/حد التنبيه/الملاحظات اختيارية تماماً
    // ولا يجوز أن تمنع الحفظ أو تُنتج «تعارض بيانات» عند تركها فارغة.
    final name = _name.text.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (name.length < 2) {
      setState(() => _error = 'اسم الصنف مطلوب (حرفين على الأقل)');
      showSnack(
        context,
        'يرجى إدخال اسم الصنف (حرفين على الأقل)',
        error: true,
      );
      return;
    }
    // تحذير ذكي فقط عند وجود صنف نشط مطابق (الأصناف المحذوفة لا تُطلق أي تحذير).
    final activeItemsForCheck =
        ref.read(itemsProvider).valueOrNull ?? const <Item>[];
    final dupMatches = _matchSimilarActiveItems(activeItemsForCheck);
    RankedItemNameMatch<Item>? exactMatch;
    for (final m in dupMatches) {
      if (m.kind == ItemNameMatchKind.exact) {
        exactMatch = m;
        break;
      }
    }
    if (exactMatch != null) {
      final keepSaving = await _confirmSaveDespiteExactDuplicate(exactMatch.item);
      if (!mounted) return;
      if (!keepSaving) return;
    }
    // سعر البيع: مطلوب كتابته، ويُقبل الصفر صراحةً (أصناف مجانية/عيّنات).
    if (_sell.text.trim().isEmpty || Fmt.parseAmount(_sell.text) == null) {
      setState(() => _error = 'سعر البيع مطلوب (0 مسموح للأصناف المجانية)');
      showSnack(
        context,
        'يرجى إدخال سعر البيع (اكتب 0 إن كان الصنف مجانياً)',
        error: true,
      );
      return;
    }
    if (_sellV < 0) {
      setState(() => _error = 'سعر البيع لا يمكن أن يكون سالباً');
      showSnack(context, 'سعر البيع لا يمكن أن يكون سالباً', error: true);
      return;
    }
    double parsedQty = widget.item?.quantity ?? 0;
    String rawSku = widget.item?.sku ?? '';
    final parsedUnits = <ItemUnit>[];
    if (!isRestaurant) {
      // سعر الشراء: مطلوب كتابته، ويُقبل الصفر (تكلفة غير معروفة/هدية).
      if (_buy.text.trim().isEmpty || Fmt.parseAmount(_buy.text) == null) {
        setState(() => _error = 'سعر الشراء مطلوب (اكتب 0 إن لم تكن هناك تكلفة)');
        showSnack(
          context,
          'يرجى إدخال سعر الشراء أو التكلفة (اكتب 0 إن لم تكن هناك تكلفة)',
          error: true,
        );
        return;
      }
      if (_buyV < 0) {
        setState(() => _error = 'سعر الشراء لا يمكن أن يكون سالباً');
        showSnack(context, 'سعر الشراء لا يمكن أن يكون سالباً', error: true);
        return;
      }
      final qVal = _qty.text.trim().isEmpty && widget.draftOnly
          ? 1.0
          : Fmt.parseAmount(_qty.text);
      if ((!widget.draftOnly && _qty.text.trim().isEmpty) || qVal == null) {
        setState(() => _error = 'الكمية مطلوبة');
        showSnack(
          context,
          'يرجى إدخال كمية الصنف قبل الحفظ (اكتب 0 إن لم يكن لديك رصيد)',
          error: true,
        );
        return;
      }
      if (qVal < 0) {
        setState(() => _error = 'الكمية لا يمكن أن تكون سالبة');
        showSnack(context, 'الكمية لا يمكن أن تكون سالبة', error: true);
        return;
      }
      parsedQty = qVal;

      rawSku = _sku.text.trim();
      if (rawSku.isNotEmpty) {
        final numSku = int.tryParse(rawSku);
        if (rawSku.length < 5 || (numSku != null && numSku < 10000)) {
          setState(() {
            _skuError = 'الباركود اليدوي 5 خانات فأكثر (من 10000 فما فوق)';
          });
          showSnack(
            context,
            'الباركود اليدوي يجب ألا يقل عن 5 خانات (يبدأ من 10000 فما فوق) لمنع التداخل مع الرقم التسلسلي للصنف.',
            error: true,
          );
          return;
        }
      }

      if (supportsMultiUnit && _unitRows.isNotEmpty) {
        final seenNames = <String>{};
        final seenBarcodes = <String>{
          if (rawSku.isNotEmpty) rawSku.toLowerCase(),
        };
        for (var idx = 0; idx < _unitRows.length; idx++) {
          final row = _unitRows[idx];
          final uName = row.nameCtrl.text.trim();
          final uFactor = Fmt.parseAmount(row.factorCtrl.text);
          final uPrice = Fmt.parseAmount(row.priceCtrl.text);
          final uBarcode = row.barcodeCtrl.text.trim();
          if (uName.isEmpty) {
            final msg = 'يرجى كتابة اسم الوحدة في وحدة التعبئة رقم ${idx + 1}';
            setState(() => _error = msg);
            showSnack(context, msg, error: true);
            return;
          }
          if (!seenNames.add(uName.toLowerCase())) {
            final msg = 'اسم وحدة التعبئة «$uName» مكرر داخل نفس الصنف';
            setState(() => _error = msg);
            showSnack(context, msg, error: true);
            return;
          }
          if (uFactor == null || !uFactor.isFinite || uFactor <= 1.0001) {
            final msg = 'أدخل عدد الحبات داخل وحدة «$uName» يدوياً (أكبر من 1)';
            setState(() => _error = msg);
            showSnack(context, msg, error: true);
            return;
          }
          if (row.priceCtrl.text.trim().isEmpty || uPrice == null || uPrice < 0) {
            final msg = 'يرجى إدخال سعر بيع صحيح لوحدة «$uName»';
            setState(() => _error = msg);
            showSnack(context, msg, error: true);
            return;
          }
          if (uBarcode.isNotEmpty) {
            final numBc = int.tryParse(uBarcode);
            if (uBarcode.length < 5 || (numBc != null && numBc < 10000)) {
              final msg =
                  'باركود وحدة «$uName» يجب أن يكون 5 خانات فأكثر (من 10000 فما فوق)';
              setState(() => _error = msg);
              showSnack(context, msg, error: true);
              return;
            }
            if (!seenBarcodes.add(uBarcode.toLowerCase())) {
              final msg =
                  'باركود «$uBarcode» مكرر مع الباركود الأساسي أو وحدة أخرى';
              setState(() => _error = msg);
              showSnack(context, msg, error: true);
              return;
            }
          }
          parsedUnits.add(
            ItemUnit(
              name: uName,
              conversionFactor: uFactor,
              sellPrice: uPrice,
              barcode: uBarcode,
            ),
          );
        }
      }
    }

    final repo = ref.read(repoProvider);
    ItemCategory? category;
    if (!isRestaurant && _categoryId != null) {
      final categories = await repo.itemCategories();
      category =
          categories.where((value) => value.id == _categoryId).firstOrNull;
    }

    final now = DateTime.now();
    final base = widget.item;
    final effectiveSectionId = _sectionId == kGeneralSectionId
        ? null
        : (_sectionId ?? category?.sectionId);
    final keepLegacyCategory = isRestaurant &&
        base != null &&
        base.sectionId == effectiveSectionId;
    setState(() => _saving = true);
    await HapticFeedback.mediumImpact();
    final it =
        (base ?? Item(name: name, createdAt: now, updatedAt: now)).copyWith(
      name: name,
      categoryId: isRestaurant
          ? (keepLegacyCategory ? base.categoryId : null)
          : category?.id,
      sectionId: effectiveSectionId,
      image: isRestaurant ? (base?.image ?? '') : (_image ?? ''),
      sku: rawSku,
      unit: isRestaurant
          ? (base?.unit ?? 'حبة')
          : (_unit.text.trim().isEmpty ? 'حبة' : _unit.text.trim()),
      buyPrice: isRestaurant ? (base?.buyPrice ?? 0) : _buyV,
      sellPrice: _sellV,
      quantity: parsedQty,
      minQuantity:
          isRestaurant ? (base?.minQuantity ?? 0) : (Fmt.parseAmount(_min.text) ?? 0),
      excludeFromShortages: isRestaurant
          ? (base?.excludeFromShortages ?? false)
          : !_includeInShortages,
      expiryDate: isRestaurant ? (base?.expiryDate ?? '') : _expiryDate.trim(),
      category: isRestaurant
          ? (keepLegacyCategory ? base.category : 'عام')
          : (category?.name ?? 'عام'),
      notes: _notes.text.trim(),
      units: supportsMultiUnit
          ? parsedUnits
          : (base?.units ?? const <ItemUnit>[]),
    );
    if (widget.draftOnly) {
      final tempId = -DateTime.now().microsecondsSinceEpoch;
      final draftItem = it.copyWith(id: tempId);
      if (mounted) {
        setState(() => _saving = false);
        Navigator.pop<Item?>(context, draftItem);
      }
      return;
    }
    try {
      await repo.saveItem(it, enforceMinBarcodeLength: !isRestaurant);
      bump(ref);
      if (mounted) Navigator.pop(context);
    } catch (e, st) {
      // (3.98.39 / D7) تسجيل تقني كامل دائماً — يظهر في logcat فقط، ثم
      // تُعرض رسالة عربية صريحة حسب نوع الخطأ بدل «تعارض في البيانات».
      debugPrint('SAVE_ITEM_FAILED: $e');
      debugPrintStack(stackTrace: st, maxFrames: 12);
      if (mounted) {
        showSnack(
          context,
          e is StateError ? e.message : 'تعذّر حفظ المنتج: $e',
          error: true,
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// اختيار صورة الصنف (من المعرض أو الكاميرا) مع خطوة اقتصاص مباشرة قبل الحفظ:
  /// عند تفعيل مزامنة الصور السحابية للمنشأة تُحفظ الصورة بدون ضغط، وإلا تُضغط بدقة 350×350 (80٪).
  Future<void> _pickImage([ImageSource source = ImageSource.gallery]) async {
    try {
      final repo = ref.read(repoProvider);
      final allowMediaSync = SubscriptionGuard.isLocalMediaSyncAllowed(
        await repo.getSetting('allow_cloud_media_sync'),
      );
      final picked = allowMediaSync
          ? await ImagePicker().pickImage(
              source: source,
              imageQuality: 100,
            )
          : await ImagePicker().pickImage(
              source: source,
              maxWidth: 1200,
              maxHeight: 1200,
              imageQuality: 95,
            );
      if (picked == null || !mounted) return;
      final croppedPath = await showImageCropDialog(
        context,
        sourcePath: picked.path,
        title: 'اقتصاص صورة الصنف',
      );
      if (croppedPath == null || croppedPath.isEmpty || !mounted) return;
      final rel = allowMediaSync
          ? await MediaPaths.saveRawItemImage(croppedPath)
          : await MediaPaths.saveCompressedItemImage(croppedPath);
      if (rel.isNotEmpty && mounted) {
        setState(() => _image = rel);
      }
    } catch (_) {}
  }

  Future<void> _showImageOptionsSheet() async {
    final currentImg = (_image ?? '').trim();
    final hasCurrentImage = currentImg.isNotEmpty;
    final previewItem = hasCurrentImage
        ? Item(
            name: _name.text.trim().isEmpty
                ? 'صورة المنتج'
                : _name.text.trim(),
            image: currentImg,
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          )
        : null;
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      shape: RoundedRectangleBorder(borderRadius: AppRadius.sheetTop),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (previewItem != null &&
                  PosItemTile.hasDisplayableImage(previewItem))
                ListTile(
                  leading: Icon(
                    Icons.zoom_in_rounded,
                    color: AppColors.primaryOf(ctx),
                  ),
                  title: Text(
                    L10n.of(ctx).tr(
                      'معاينة الصورة',
                      'Preview Image',
                    ),
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    showPosItemImagePreviewDialog(context, item: previewItem);
                  },
                ),
              ListTile(
                leading: Icon(
                  Icons.photo_library_outlined,
                  color: AppColors.primaryOf(ctx),
                ),
                title: Text(
                  L10n.of(ctx).tr(
                    'اختيار من المعرض (Gallery)',
                    'Choose from Gallery',
                  ),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  _pickImage(ImageSource.gallery);
                },
              ),
              ListTile(
                leading: Icon(
                  Icons.photo_camera_outlined,
                  color: AppColors.primaryOf(ctx),
                ),
                title: Text(
                  L10n.of(ctx).tr(
                    'التقاط صورة (Camera)',
                    'Take a Photo (Camera)',
                  ),
                  style: const TextStyle(fontWeight: FontWeight.w700),
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  _pickImage(ImageSource.camera);
                },
              ),
              if (hasCurrentImage) ...[
                const Divider(height: 8),
                ListTile(
                  leading: Icon(
                    Icons.delete_outline_rounded,
                    color: AppColors.dangerOf(ctx),
                  ),
                  title: Text(
                    L10n.of(ctx).tr(
                      'حذف الصورة الحالية',
                      'Delete Current Image',
                    ),
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      color: AppColors.dangerOf(ctx),
                    ),
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    setState(() => _image = '');
                  },
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final categoriesState = ref.watch(itemCategoriesProvider);
    final profit = _sellV - _buyV;
    final displayPlu = widget.item?.plu ?? _nextPlu;
    final hasImage = (_image ?? '').isNotEmpty && MediaPaths.exists(_image ?? '');

    final allCats = categoriesState.valueOrNull ?? const <ItemCategory>[];
    final scopedCats = _sectionId == null
        ? allCats
        : allCats
            .where((c) => c.sectionId == _sectionId || c.sectionId == null)
            .toList();
    final validCatId =
        scopedCats.any((c) => c.id == _categoryId) ? _categoryId : null;

    return _BrandSheet(
      child: Padding(
        // (3.98.35) showDialog يرفع النافذة تلقائياً فوق الكيبورد، فإضافة
        // viewInsets هنا كانت تُنشئ فراغاً أبيض هائلاً أسفل زر الحفظ وتضغط
        // منطقة الحقول. الحشو الآن ثابت بسيط، وزر الحفظ أسفل البطاقة مباشرة.
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // ترويسة مدمجة مع الرقم التسلسلي للصنف (#1, #2, ...) بخط صغير
            Row(
              children: [
                Icon(
                  isRestaurant
                      ? Icons.restaurant_menu_rounded
                      : Icons.inventory_2_outlined,
                  size: 18,
                  color: AppColors.primaryOf(context),
                ),
                const SizedBox(width: 7),
                Text(
                  widget.item == null ? 'إضافة صنف جديد' : 'تعديل الصنف',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w800,
                        fontSize: 13.5,
                      ),
                ),
                if (displayPlu != null) ...[
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.primarySoftOf(context),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      '#$displayPlu',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w800,
                        color: AppColors.primaryOf(context),
                      ),
                    ),
                  ),
                ],
                const Spacer(),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.close, size: 20),
                ),
              ],
            ),
            const SizedBox(height: 6),

            Flexible(
              child: SingleChildScrollView(
                padding: EdgeInsets.zero,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
            // ══ الصف 1: القسم (والفئة لغير المطاعم) جنباً إلى جنب مع زر (+) مدمج ══
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Consumer(
                    builder: (ctx, rref, _) {
                      final secs =
                          rref.watch(sectionsProvider).valueOrNull ?? const [];
                      final validSecId =
                          secs.any((s) => s.id == _sectionId) ? _sectionId : null;
                      return Row(
                        children: [
                          Expanded(
                            child: DropdownButtonFormField<int?>(
                              initialValue: validSecId,
                              isExpanded: true,
                              decoration: InputDecoration(
                                labelText: ctx.tr('القسم'),
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 9,
                                ),
                              ),
                              items: [
                                DropdownMenuItem<int?>(
                                  value: null,
                                  child: Text(
                                    ctx.tr('عام'),
                                    style: const TextStyle(fontSize: 12.5),
                                  ),
                                ),
                                for (final sec in secs)
                                  DropdownMenuItem<int?>(
                                    value: sec.id,
                                    child: Text(
                                      sec.name,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 12.5),
                                    ),
                                  ),
                              ],
                              onChanged: (v) => setState(() {
                                _sectionId = v;
                                _categoryId = null;
                              }),
                            ),
                          ),
                          const SizedBox(width: 4),
                          SizedBox(
                            width: 34,
                            height: 38,
                            child: IconButton.filledTonal(
                              padding: EdgeInsets.zero,
                              tooltip: ctx.tr('إضافة قسم جديد'),
                              onPressed: _addSection,
                              icon: const Icon(Icons.add, size: 18),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
                if (!isRestaurant) ...[
                  const SizedBox(width: 8),
                  Expanded(
                    child: Row(
                      children: [
                        Expanded(
                          child: DropdownButtonFormField<int?>(
                            initialValue: validCatId,
                            isExpanded: true,
                            decoration: InputDecoration(
                              labelText: context.tr('الفئة'),
                              errorText: _categoryError,
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 9,
                              ),
                            ),
                            items: [
                              DropdownMenuItem<int?>(
                                value: null,
                                child: Text(
                                  context.tr('عام'),
                                  style: const TextStyle(fontSize: 12.5),
                                ),
                              ),
                              ...sortCategoriesHierarchically(scopedCats).map(
                                (entry) => DropdownMenuItem<int?>(
                                  value: entry.category.id,
                                  child: Text(
                                    entry.pathLabel,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12.5),
                                  ),
                                ),
                              ),
                            ],
                            onChanged: (value) {
                              setState(() {
                                _categoryId = value;
                                _categoryError = null;
                              });
                            },
                          ),
                        ),
                        const SizedBox(width: 4),
                        SizedBox(
                          width: 34,
                          height: 38,
                          child: IconButton.filledTonal(
                            padding: EdgeInsets.zero,
                            tooltip: context.tr('إضافة فئة جديدة'),
                            onPressed: _addCategory,
                            icon: const Icon(Icons.add, size: 18),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 8),

            // ══ الصف 2: اسم الصنف وبجانبه أيقونة صغيرة للصورة (مخفية للمطاعم) ══
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: TextField(
                    controller: _name,
                    autofocus: widget.item == null,
                    decoration: InputDecoration(
                      labelText: context.tr('اسم الصنف *'),
                      prefixIcon: const Icon(Icons.label_outline, size: 19),
                      errorText: _error,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 10,
                      ),
                    ),
                    onChanged: (_) {
                      setState(() {
                        if (_error != null) _error = null;
                      });
                    },
                  ),
                ),
                if (!isRestaurant) ...[
                  const SizedBox(width: 8),
                  Tooltip(
                    message: hasImage ? 'تغيير أو حذف صورة الصنف' : 'إضافة صورة للصنف',
                    child: InkWell(
                      borderRadius: BorderRadius.circular(11),
                      onTap: _showImageOptionsSheet,
                      onLongPress: hasImage
                          ? () {
                              final previewItem = Item(
                                name: _name.text.trim().isEmpty
                                    ? 'صورة المنتج'
                                    : _name.text.trim(),
                                image: (_image ?? '').trim(),
                                createdAt: DateTime.now(),
                                updatedAt: DateTime.now(),
                              );
                              if (PosItemTile.hasDisplayableImage(previewItem)) {
                                HapticFeedback.mediumImpact();
                                showPosItemImagePreviewDialog(
                                  context,
                                  item: previewItem,
                                );
                              }
                            }
                          : null,
                      child: Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: AppColors.primarySoftOf(context),
                          borderRadius: BorderRadius.circular(11),
                          border: Border.all(
                            color: hasImage
                                ? AppColors.primaryOf(context)
                                : AppColors.borderOf(context),
                          ),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: hasImage
                            ? Stack(
                                fit: StackFit.expand,
                                children: [
                                  Image(
                                    image: ResizeImage(
                                      FileImage(
                                        File(MediaPaths.toAbsolute(_image!)),
                                      ),
                                      width: crispCacheWidth(context, 48),
                                    ),
                                    fit: BoxFit.cover,
                                  ),
                                  PositionedDirectional(
                                    bottom: 2,
                                    end: 2,
                                    child: Container(
                                      padding: const EdgeInsets.all(2),
                                      decoration: BoxDecoration(
                                        color: Colors.black.withValues(alpha: 0.6),
                                        shape: BoxShape.circle,
                                      ),
                                      child: const Icon(
                                        Icons.photo_camera_outlined,
                                        size: 10,
                                        color: Colors.white,
                                      ),
                                    ),
                                  ),
                                ],
                              )
                            : Icon(
                                Icons.add_a_photo_outlined,
                                size: 20,
                                color: AppColors.primaryOf(context),
                              ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
            Builder(
              builder: (ctx) {
                final activeItems =
                    ref.watch(itemsProvider).valueOrNull ?? const <Item>[];
                final matches = _matchSimilarActiveItems(activeItems);
                if (matches.isEmpty) return const SizedBox.shrink();
                final hasExact =
                    matches.any((m) => m.kind == ItemNameMatchKind.exact);
                final accent = hasExact
                    ? AppColors.dangerOf(ctx)
                    : AppColors.accentOf(ctx);
                final softBg = hasExact
                    ? AppColors.dangerSoftOf(ctx)
                    : AppColors.accentSoftOf(ctx);
                return Container(
                  margin: const EdgeInsets.only(top: 6),
                  decoration: BoxDecoration(
                    color: softBg,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: accent.withValues(alpha: 0.45),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(10, 7, 10, 4),
                        child: Row(
                          children: [
                            Icon(
                              hasExact
                                  ? Icons.error_outline_rounded
                                  : Icons.search_rounded,
                              size: 16,
                              color: accent,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                hasExact
                                    ? 'تنبيه: يوجد صنف نشط مسجّل مسبقاً بنفس الاسم أو بصيغة مطابقة'
                                    : 'أصناف مشابهة مسجّلة بالفعل في المنشأة (تأكد قبل الإضافة):',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  color: accent,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      for (final m in matches) ...[
                        Divider(
                          height: 1,
                          color: accent.withValues(alpha: 0.16),
                        ),
                        InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: widget.onSelectExisting == null
                              ? null
                              : () {
                                  final cb = widget.onSelectExisting;
                                  Navigator.of(ctx).pop();
                                  cb?.call(m.item);
                                },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  m.kind == ItemNameMatchKind.exact
                                      ? Icons.warning_amber_rounded
                                      : Icons.inventory_2_outlined,
                                  size: 15,
                                  color: m.kind == ItemNameMatchKind.exact
                                      ? AppColors.dangerOf(ctx)
                                      : AppColors.text2Of(ctx),
                                ),
                                const SizedBox(width: 7),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        m.item.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w700,
                                          color: AppColors.textOf(ctx),
                                        ),
                                      ),
                                      Text(
                                        [
                                          'الكمية: ${Fmt.qty(m.item.quantity)}',
                                          'السعر: ${Fmt.money(m.item.sellPrice)}',
                                          if (m.item.category.trim().isNotEmpty)
                                            m.item.category.trim(),
                                        ].join(' • '),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 10.5,
                                          color: AppColors.text2Of(ctx),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                if (widget.onSelectExisting != null)
                                  Text(
                                    'عرض',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w700,
                                      color: AppColors.primaryOf(ctx),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                );
              },
            ),
            const SizedBox(height: 8),

            // ══ الصف 3: الباركود والوحدة (لغير المطاعم) ══
            if (!isRestaurant) ...[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    flex: 7,
                    child: TextField(
                      controller: _sku,
                      decoration: InputDecoration(
                        // (3.98.35) تسمية قصيرة + خط أصغر + أيقونات أضيق حتى
                        // لا تظهر «الباركود (5 خانات ...» مقطوعة بعلامة (...).
                        labelText: context.tr('الباركود'),
                        hintText: context.tr('5 خانات فأكثر'),
                        errorText: _skuError,
                        isDense: true,
                        labelStyle: const TextStyle(fontSize: 11.5),
                        floatingLabelStyle: const TextStyle(fontSize: 11),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 10,
                        ),
                        prefixIcon: const Icon(Icons.qr_code, size: 16),
                        prefixIconConstraints: const BoxConstraints(
                          minWidth: 28,
                          minHeight: 28,
                        ),
                        suffixIconConstraints: const BoxConstraints(
                          minWidth: 52,
                          minHeight: 28,
                        ),
                        suffixIcon: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 26,
                                minHeight: 26,
                              ),
                              tooltip: context.tr('توليد باركود تلقائي (+)'),
                              icon: Icon(
                                Icons.add_circle_outline,
                                size: 17,
                                color: AppColors.primaryOf(context),
                              ),
                              onPressed: _generateAutoBarcode,
                            ),
                            IconButton(
                              visualDensity: VisualDensity.compact,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(
                                minWidth: 26,
                                minHeight: 26,
                              ),
                              tooltip: context.tr('مسح الباركود بالكاميرا'),
                              icon: const Icon(Icons.barcode_reader, size: 17),
                              onPressed: () async {
                                final code = await scanBarcode(context);
                                if (code != null && code.isNotEmpty) {
                                  setState(() {
                                    _sku.text = code;
                                    _skuError = null;
                                  });
                                }
                              },
                            ),
                          ],
                        ),
                      ),
                      onChanged: (_) {
                        if (_skuError != null) setState(() => _skuError = null);
                      },
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 3,
                    child: TextField(
                      controller: _unit,
                      decoration: InputDecoration(
                        labelText: ref.watch(supportsMultiUnitProvider)
                            ? 'الوحدة الصغرى'
                            : 'الوحدة',
                        helperText: ref.watch(supportsMultiUnitProvider)
                            ? 'معامل التحويل = 1'
                            : null,
                        helperStyle: const TextStyle(fontSize: 9.5),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 10,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
            ],

            // ══ الصف 4: سعر الشراء وسعر البيع وربح الوحدة (للمطاعم: سعر البيع فقط) ══
            if (isRestaurant)
              _AmountField(
                controller: _sell,
                label: 'سعر البيع',
                icon: Icons.sell_outlined,
                words: false,
                thousandsSeparator: true,
                compact: true,
              )
            else
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    flex: 4,
                    child: _AmountField(
                      controller: _buy,
                      label: 'سعر الشراء',
                      icon: Icons.shopping_cart_outlined,
                      words: false,
                      thousandsSeparator: true,
                      compact: true,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    flex: 4,
                    child: _AmountField(
                      controller: _sell,
                      label: 'سعر البيع',
                      icon: Icons.sell_outlined,
                      words: false,
                      thousandsSeparator: true,
                      compact: true,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    flex: 3,
                    child: Container(
                      height: 42,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: profit >= 0
                            ? AppColors.greenSoftOf(context)
                            : AppColors.dangerSoftOf(context),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: (profit >= 0
                                  ? AppColors.greenOf(context)
                                  : AppColors.dangerOf(context))
                              .withValues(alpha: 0.35),
                        ),
                      ),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            'ربح الوحدة',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 9.5,
                              fontWeight: FontWeight.w700,
                              color: AppColors.text2Of(context),
                            ),
                          ),
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              Fmt.money(profit, 0),
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w900,
                                color: profit >= 0
                                    ? AppColors.greenOf(context)
                                    : AppColors.dangerOf(context),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            const SizedBox(height: 8),

            // ══ الصف 5: الكمية، حد التنبيه، والملاحظات (للمطاعم: الملاحظات فقط) ══
            if (isRestaurant)
              TextField(
                controller: _notes,
                maxLines: 1,
                decoration: InputDecoration(
                  labelText: context.tr('ملاحظات'),
                  isDense: true,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 10,
                  ),
                ),
              )
            else
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    flex: 3,
                    child: _AmountField(
                      controller: _qty,
                      label: 'الكمية',
                      icon: Icons.inventory_outlined,
                      compact: true,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    flex: 3,
                    child: _AmountField(
                      controller: _min,
                      label: 'حد التنبيه',
                      icon: Icons.warning_amber_outlined,
                      compact: true,
                      leadingWidget: Tooltip(
                        message: _includeInShortages
                            ? 'مفعّل في قائمة النواقص (اضغط للاستبعاد)'
                            : 'مستبعد نهائياً من قائمة النواقص (اضغط للتفعيل)',
                        child: InkWell(
                          borderRadius: BorderRadius.circular(20),
                          onTap: () {
                            HapticFeedback.selectionClick();
                            setState(
                              () => _includeInShortages = !_includeInShortages,
                            );
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 180),
                              width: 13,
                              height: 13,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: _includeInShortages
                                    ? const Color(0xFF10B981)
                                    : Colors.transparent,
                                border: Border.all(
                                  color: _includeInShortages
                                      ? const Color(0xFF10B981)
                                      : AppColors.text3Of(context),
                                  width: 1.6,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    flex: 4,
                    child: TextField(
                      controller: _notes,
                      maxLines: 1,
                      decoration: InputDecoration(
                        labelText: context.tr('ملاحظات'),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 10,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            const SizedBox(height: 8),
            if (!isRestaurant && ref.watch(supportsMultiUnitProvider)) ...[
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: AppColors.surface2Of(context),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: AppColors.borderOf(context)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.layers_outlined,
                          size: 17,
                          color: AppColors.primaryOf(context),
                        ),
                        const SizedBox(width: 6),
                        const Expanded(
                          child: Text(
                            'وحدات التعبئة الإضافية',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                        FilledButton.tonalIcon(
                          key: const ValueKey('add_item_unit_btn'),
                          style: FilledButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 4,
                            ),
                          ),
                          onPressed: _addUnitRow,
                          icon: const Icon(Icons.add_rounded, size: 16),
                          label: Text(
                            context.tr('+ إضافة وحدة تعبئة'),
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (_unitRows.isEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          'اختياري: أضف باكت أو كرتون مع عدد الحبات وسعر البيع وباركود مستقل لكل وحدة (المخزون يُحسب بالوحدة الصغرى دائماً).',
                          style: TextStyle(
                            fontSize: 10.5,
                            color: AppColors.text2Of(context),
                          ),
                        ),
                      )
                    else ...[
                      Padding(
                        padding: const EdgeInsets.only(top: 4, bottom: 6),
                        child: Text(
                          'تُخصم الحركات من المخزون بالوحدة الصغرى (${_unit.text.trim().isEmpty ? 'حبة' : _unit.text.trim()})؛ أي تعديل لاحق للمعامل يسري على الحركات الجديدة فقط.',
                          style: TextStyle(
                            fontSize: 10.5,
                            color: AppColors.text2Of(context),
                          ),
                        ),
                      ),
                      for (var ui = 0; ui < _unitRows.length; ui++)
                        Container(
                          key: ValueKey('item_unit_row_$ui'),
                          margin: const EdgeInsets.only(bottom: 8),
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: AppColors.surfaceOf(context),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: AppColors.borderOf(context),
                            ),
                          ),
                          child: Column(
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    flex: 5,
                                    child: TextField(
                                      controller: _unitRows[ui].nameCtrl,
                                      decoration: InputDecoration(
                                        labelText: context.tr('اسم الوحدة (باكت/كرتون)'),
                                        isDense: true,
                                        contentPadding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 9,
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    flex: 4,
                                    child: TextField(
                                      controller: _unitRows[ui].factorCtrl,
                                      keyboardType:
                                          const TextInputType.numberWithOptions(
                                        decimal: true,
                                      ),
                                      decoration: InputDecoration(
                                        labelText:
                                            'عدد ${_unit.text.trim().isEmpty ? 'الحبات' : _unit.text.trim()}',
                                        hintText: context.tr('يدوياً'),
                                        isDense: true,
                                        contentPadding:
                                            const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 9,
                                        ),
                                      ),
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: context.tr('حذف الوحدة'),
                                    visualDensity: VisualDensity.compact,
                                    icon: Icon(
                                      Icons.delete_outline_rounded,
                                      size: 18,
                                      color: AppColors.dangerOf(context),
                                    ),
                                    onPressed: () => _removeUnitRow(ui),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Row(
                                children: [
                                  Expanded(
                                    flex: 4,
                                    child: TextField(
                                      controller: _unitRows[ui].priceCtrl,
                                      keyboardType:
                                          const TextInputType.numberWithOptions(
                                        decimal: true,
                                      ),
                                      inputFormatters: const [
                                        ThousandsFormatter(),
                                      ],
                                      decoration: InputDecoration(
                                        labelText: context.tr('سعر بيع الوحدة'),
                                        isDense: true,
                                        contentPadding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 9,
                                        ),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Expanded(
                                    flex: 6,
                                    child: TextField(
                                      controller: _unitRows[ui].barcodeCtrl,
                                      decoration: InputDecoration(
                                        labelText: context.tr('باركود الوحدة (اختياري)'),
                                        isDense: true,
                                        contentPadding:
                                            const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 9,
                                        ),
                                        suffixIconConstraints:
                                            const BoxConstraints(
                                          minWidth: 52,
                                          minHeight: 28,
                                        ),
                                        suffixIcon: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            IconButton(
                                              visualDensity:
                                                  VisualDensity.compact,
                                              padding: EdgeInsets.zero,
                                              constraints: const BoxConstraints(
                                                minWidth: 26,
                                                minHeight: 26,
                                              ),
                                              tooltip: context.tr('توليد باركود للوحدة'),
                                              icon: Icon(
                                                Icons.add_circle_outline,
                                                size: 17,
                                                color: AppColors.primaryOf(
                                                  context,
                                                ),
                                              ),
                                              onPressed: () =>
                                                  _generateUnitBarcode(ui),
                                            ),
                                            IconButton(
                                              visualDensity:
                                                  VisualDensity.compact,
                                              padding: EdgeInsets.zero,
                                              constraints: const BoxConstraints(
                                                minWidth: 26,
                                                minHeight: 26,
                                              ),
                                              tooltip: context.tr('مسح باركود الوحدة'),
                                              icon: const Icon(
                                                Icons.barcode_reader,
                                                size: 17,
                                              ),
                                              onPressed: () async {
                                                final code = await scanBarcode(
                                                  context,
                                                );
                                                if (code != null &&
                                                    code.isNotEmpty &&
                                                    mounted &&
                                                    ui < _unitRows.length) {
                                                  setState(() {
                                                    _unitRows[ui]
                                                        .barcodeCtrl
                                                        .text = code;
                                                    _error = null;
                                                  });
                                                }
                                              },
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
                        ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
            if (!_isElectronicsActivity && !isRestaurant) ...[
            // ══ حقل اختياري ومختصر لتاريخ الصلاحية (لا يثقل الأصناف بدون صلاحية) ══
            InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: () async {
                final initial = safeParseNullableDateTime(_expiryDate) ??
                    DateTime.now().add(const Duration(days: 180));
                final picked = await showDatePicker(
                  context: context,
                  initialDate: initial,
                  firstDate: DateTime(2020),
                  lastDate: DateTime(2100),
                );
                if (picked != null && mounted) {
                  final formatted =
                      '${picked.year.toString().padLeft(4, '0')}-${picked.month.toString().padLeft(2, '0')}-${picked.day.toString().padLeft(2, '0')}';
                  setState(() => _expiryDate = formatted);
                }
              },
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: _expiryDate.isEmpty
                      ? AppColors.surface2Of(context)
                      : AppColors.primarySoftOf(context),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: _expiryDate.isEmpty
                        ? AppColors.borderOf(context)
                        : AppColors.primaryOf(context).withValues(alpha: 0.4),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.event_available_outlined,
                      size: 17,
                      color: _expiryDate.isEmpty
                          ? AppColors.text3Of(context)
                          : AppColors.primaryOf(context),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _expiryDate.isEmpty
                            ? 'تاريخ الصلاحية (اختياري — اضغط للتحديد)'
                            : 'تاريخ الصلاحية: $_expiryDate',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: _expiryDate.isEmpty
                              ? FontWeight.w500
                              : FontWeight.w700,
                          color: _expiryDate.isEmpty
                              ? AppColors.text2Of(context)
                              : AppColors.textOf(context),
                        ),
                      ),
                    ),
                    if (_expiryDate.isNotEmpty)
                      InkWell(
                        borderRadius: BorderRadius.circular(12),
                        onTap: () => setState(() => _expiryDate = ''),
                        child: Padding(
                          padding: const EdgeInsets.all(2),
                          child: Icon(
                            Icons.close_rounded,
                            size: 17,
                            color: AppColors.dangerOf(context),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            ]
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),

            SizedBox(
              width: double.infinity,
              height: 44,
              child: FilledButton.icon(
                onPressed: _saving ? null : _save,
                icon: const Icon(Icons.save_outlined, size: 17),
                label: _saving
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text(context.tr('حفظ المنتج')),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _loadElectronicsActivityFlag() async {
    try {
      final st = await ref.read(repoProvider).settings();
      final act = (st['businessActivity'] ?? '').trim();
      if (mounted) {
        setState(() => _isElectronicsActivity = act.contains('إلكترونيات'));
      }
    } catch (_) {}
  }
}


/// حقل مبلغ مع آلة حاسبة سريعة وفواصل آلاف تلقائية عند الحاجة.
class _AmountField extends StatelessWidget {
  final TextEditingController controller;
  final String label;
  final IconData icon;
  final bool words;
  final bool thousandsSeparator;
  final bool compact;
  final Widget? leadingWidget;
  const _AmountField({
    required this.controller,
    required this.label,
    required this.icon,
    this.words = false,
    this.thousandsSeparator = false,
    this.compact = false,
    this.leadingWidget,
  });

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: controller,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: thousandsSeparator
                ? const [ThousandsFormatter()]
                : null,
            style: compact ? const TextStyle(fontSize: 13) : null,
            decoration: InputDecoration(
              labelText: label,
              isDense: compact,
              contentPadding: compact
                  ? const EdgeInsets.symmetric(horizontal: 8, vertical: 10)
                  : null,
              prefixIcon: leadingWidget ?? (compact ? null : Icon(icon)),
              prefixIconConstraints: leadingWidget != null
                  ? const BoxConstraints(minWidth: 26, minHeight: 26)
                  : null,
              suffixIcon: IconButton(
                visualDensity: VisualDensity.compact,
                padding: EdgeInsets.zero,
                constraints: compact
                    ? const BoxConstraints(minWidth: 28, minHeight: 28)
                    : null,
                tooltip: context.tr('آلة حاسبة'),
                icon: Icon(Icons.calculate_outlined, size: compact ? 17 : 20),
                onPressed: () async {
                  final v =
                      await openCalculator(context, initial: controller.text);
                  if (v != null) {
                    final raw =
                        v == v.roundToDouble() ? '${v.toInt()}' : '$v';
                    controller.text = thousandsSeparator
                        ? const ThousandsFormatter()
                            .formatEditUpdate(
                              TextEditingValue.empty,
                              TextEditingValue(text: raw),
                            )
                            .text
                        : raw;
                  }
                },
              ),
            ),
          ),
          if (words) AmountWords(controller: controller),
        ],
      );
}

/// غلاف موحّد للنوافذ المنبثقة: نافذة حوار وسطية مدمجة (Compact Centered Dialog)
/// بحواف دائرية أنيقة وتمرير سلس يرتفع تلقائياً فوق لوحة المفاتيح.
class _BrandSheet extends StatelessWidget {
  const _BrandSheet({required this.child, this.scrollable = false});

  final Widget child;

  /// يغلّف المحتوى بمنطقة تمرير (للنماذج القصيرة التي لا تملك واحدة).
  final bool scrollable;

  @override
  Widget build(BuildContext context) => Dialog(
        backgroundColor: AppColors.surfaceOf(context),
        surfaceTintColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 16),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
        ),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: scrollable ? SingleChildScrollView(child: child) : child,
        ),
      );
}

/// (2026-09-24) منتقيا الأيقونة واللون مع معاينة فورية لشكل الكرت.
class _BrandPickers extends ConsumerWidget {
  const _BrandPickers({
    required this.iconKey,
    required this.color,
    required this.onIcon,
    required this.onColor,
  });

  final String iconKey;
  final String color;
  final ValueChanged<String> onIcon;
  final ValueChanged<String> onColor;

  /// النغمة الفعالة: مفتاح باستيل أو لون HEX مخصّص أو نغمة الأيقونة التلقائية.
  AppTone get _tone =>
      IconCatalog.resolveTone(colorHex: color, iconKey: iconKey);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isRestaurant = ref.watch(isRestaurantActivityProvider);
    final tone = _tone;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            // معاينة مدمجة مع زر اختيار الأيقونة في صف واحد أنيق.
            InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: () async {
                final picked = await showIconPicker(
                  context,
                  initialKey: iconKey,
                  restaurantOnly: isRestaurant,
                );
                if (picked != null) onIcon(picked);
              },
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                decoration: BoxDecoration(
                  color: tone.foreground.withValues(alpha: 0.13),
                  borderRadius: BorderRadius.circular(12),
                  border:
                      Border.all(color: tone.foreground.withValues(alpha: .30)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Icon(
                        IconCatalog.of(iconKey),
                        size: 17,
                        color: tone.foreground,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      'اختيار أيقونة',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: tone.foreground,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'لون البطاقة',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: AppColors.text2Of(context),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        ColorTonePicker(value: color, onChanged: onColor),
      ],
    );
  }
}

/// صورة الصنف أعلى بطاقة الشبكة (ملف محلي) مع بديل أيقوني باستيل ملون وحي.
class _ItemThumb extends StatelessWidget {
  const _ItemThumb({required this.image});

  final String image;

  @override
  Widget build(BuildContext context) {
    final hasImage = image.isNotEmpty && MediaPaths.exists(image);
    const tone = AppTone.blue;
    final placeholder = Container(
      color: tone.foreground.withValues(alpha: 0.12),
      child: Center(
        child: Container(
          width: 46,
          height: 46,
          decoration: BoxDecoration(
            color: tone.foreground.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Icon(
            Icons.inventory_2_outlined,
            size: 26,
            color: tone.foreground,
          ),
        ),
      ),
    );
    if (!hasImage) return placeholder;
    return Image.file(
      File(MediaPaths.toAbsolute(image)),
      fit: BoxFit.cover,
      // (PR-8) حدة Retina لصورة الصنف بالشبكة.
      cacheWidth: crispCacheWidth(context, 280),
      filterQuality: FilterQuality.medium,
      gaplessPlayback: true,
      errorBuilder: (_, __, ___) => placeholder,
    );
  }
}

/// صورة الصنف المصغّرة (ملف محلي) مع بديل أيقوني آمن — تستخدمها بطاقة القائمة.
class _Thumb extends StatelessWidget {
  final String image;

  /// نصف قطر الصورة وحجم بديلها — ثوابت (الاستدعاء الوحيد يستخدمها).
  static const double radius = 13;
  static const double size = 26;

  const _Thumb({required this.image});

  @override
  Widget build(BuildContext context) {
    final path = image.isEmpty ? '' : MediaPaths.toAbsolute(image);
    final file = path.isEmpty ? null : File(path);
    final hasImage = file != null && MediaPaths.exists(image);
    return Container(
      width: radius == 0 ? null : 52,
      height: radius == 0 ? null : 52,
      decoration: BoxDecoration(
        color: AppTone.blue.foreground.withValues(alpha: 0.13),
        borderRadius: BorderRadius.circular(radius),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: hasImage
            ? Image.file(
                file,
                fit: BoxFit.cover,
                // (PR-8) حدة Retina للمصغّرة (52px).
                cacheWidth: crispCacheWidth(context, 52),
                filterQuality: FilterQuality.medium,
                gaplessPlayback: true,
                errorBuilder: (_, __, ___) => _fallback(context),
              )
            : _fallback(context),
      ),
    );
  }

  Widget _fallback(BuildContext context) => Center(
        child: Icon(
          Icons.inventory_2_outlined,
          size: size,
          color: AppTone.blue.foreground,
        ),
      );
}

/// يفتح نافذة قائمة النواقص المنفصلة والمرتبة كنافذة منبثقة وسط الشاشة مع فرز الأقسام متعدد الاختيار وإمكانية حفظها كصورة PNG أو ملف PDF.
Future<void> openShortagesListSheet(
  BuildContext context,
  WidgetRef ref,
) async {
  // (3.98.34) صفحة كاملة مستقلة بدل النافذة المنبثقة.
  await Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (_) => Scaffold(
        appBar: AppBar(
          title: Text(
            context.tr('قائمة النواقص وطلب البضاعة'),
            style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 15),
          ),
          centerTitle: true,
          leading: IconButton(
            icon: const Icon(Icons.arrow_forward_rounded),
            onPressed: () => Navigator.of(context).pop(),
          ),
        ),
        body: SafeArea(child: _ShortagesListSheet(parentContext: context, fullPage: true)),
      ),
    ),
  );
}

class _ShortageDraftRow {
  final Item item;
  bool selected;
  double requiredQty;

  _ShortageDraftRow({
    required this.item,
    this.selected = true,
    required this.requiredQty,
  });
}

class _ShortageGroupOption {
  final String key;
  final String label;
  final int count;

  const _ShortageGroupOption({
    required this.key,
    required this.label,
    required this.count,
  });
}

class _ShortagesListSheet extends ConsumerStatefulWidget {
  final BuildContext parentContext;
  final bool fullPage;
  const _ShortagesListSheet({
    required this.parentContext,
    this.fullPage = false,
  });

  @override
  ConsumerState<_ShortagesListSheet> createState() =>
      _ShortagesListSheetState();
}

class _ShortagesListSheetState extends ConsumerState<_ShortagesListSheet> {
  final List<_ShortageDraftRow> _rows = [];
  final Set<String> _selectedGroupKeys = <String>{};
  bool _initialized = false;
  bool _busyImage = false;
  bool _busyPdf = false;
  String _searchAddQuery = '';
  int _filterTab = 0; // 0 = الكل، 1 = نافدة (0)، 2 = تحت حد التنبيه

  void _sortRows() {
    _rows.sort((a, b) {
      final ao = a.item.quantity <= 0 ? 0 : 1;
      final bo = b.item.quantity <= 0 ? 0 : 1;
      final c = ao.compareTo(bo);
      if (c != 0) return c;
      final q = a.item.quantity.compareTo(b.item.quantity);
      if (q != 0) return q;
      return a.item.name
          .trim()
          .toLowerCase()
          .compareTo(b.item.name.trim().toLowerCase());
    });
  }

  void _initRows(List<Item> allItems) {
    if (_initialized) return;
    _initialized = true;
    final shortages = allItems.where(isShortageItem).toList();
    for (final it in shortages) {
      double suggested = 1;
      if (it.minQuantity > 0) {
        final diff = it.minQuantity - it.quantity;
        suggested = diff > 0 ? diff : it.minQuantity;
      } else if (it.quantity <= 0) {
        suggested = 5;
      }
      _rows.add(
        _ShortageDraftRow(
          item: it,
          selected: true,
          requiredQty: suggested,
        ),
      );
    }
    _sortRows();
  }

  Set<String> _itemGroupKeys(
    Item item,
    Map<int, Section> sectionsById,
    Map<int, ItemCategory> categoriesById,
  ) {
    final keys = <String>{};
    final secId = item.sectionId;
    if (secId != null && sectionsById.containsKey(secId)) {
      keys.add('sec:$secId');
    }
    final catId = item.categoryId;
    if (catId != null && categoriesById.containsKey(catId)) {
      keys.add('cat:$catId');
      final catSecId = categoriesById[catId]?.sectionId;
      if (catSecId != null && sectionsById.containsKey(catSecId)) {
        keys.add('sec:$catSecId');
      }
    }
    final rawCat = item.category.trim();
    if (rawCat.isNotEmpty) {
      keys.add('raw:${rawCat.toLowerCase()}');
    }
    if (keys.isEmpty) {
      keys.add('uncategorized');
    }
    return keys;
  }

  List<_ShortageGroupOption> _buildGroupOptions(
    List<Section> sections,
    List<ItemCategory> categories,
  ) {
    final secById = <int, Section>{
      for (final s in sections)
        if (s.id != null) s.id!: s,
    };
    final catById = <int, ItemCategory>{
      for (final c in categories)
        if (c.id != null) c.id!: c,
    };
    final options = <_ShortageGroupOption>[];
    final addedLabelsLower = <String>{};

    for (final s in sections) {
      if (s.id == null) continue;
      final key = 'sec:${s.id}';
      final cnt = _rows
          .where((r) => _itemGroupKeys(r.item, secById, catById).contains(key))
          .length;
      if (cnt > 0) {
        options.add(_ShortageGroupOption(key: key, label: s.name, count: cnt));
        addedLabelsLower.add(s.name.trim().toLowerCase());
      }
    }

    for (final c in categories) {
      if (c.id == null) continue;
      final key = 'cat:${c.id}';
      final cnt = _rows
          .where((r) => _itemGroupKeys(r.item, secById, catById).contains(key))
          .length;
      if (cnt > 0 && !addedLabelsLower.contains(c.name.trim().toLowerCase())) {
        options.add(_ShortageGroupOption(key: key, label: c.name, count: cnt));
        addedLabelsLower.add(c.name.trim().toLowerCase());
      }
    }

    final rawNames = <String, String>{};
    for (final r in _rows) {
      final raw = r.item.category.trim();
      if (raw.isNotEmpty && !addedLabelsLower.contains(raw.toLowerCase())) {
        rawNames.putIfAbsent(raw.toLowerCase(), () => raw);
      }
    }
    for (final entry in rawNames.entries) {
      final key = 'raw:${entry.key}';
      final cnt = _rows
          .where((r) => _itemGroupKeys(r.item, secById, catById).contains(key))
          .length;
      if (cnt > 0) {
        options.add(
          _ShortageGroupOption(key: key, label: entry.value, count: cnt),
        );
      }
    }

    final uncatCount = _rows
        .where((r) =>
            _itemGroupKeys(r.item, secById, catById).contains('uncategorized'))
        .length;
    if (uncatCount > 0 && options.isNotEmpty) {
      options.add(
        _ShortageGroupOption(
          key: 'uncategorized',
          label: 'عام / غير مصنف',
          count: uncatCount,
        ),
      );
    }

    return options;
  }

  bool _matchesSelectedGroups(
    Item item,
    Map<int, Section> secById,
    Map<int, ItemCategory> catById,
  ) {
    if (_selectedGroupKeys.isEmpty) return true;
    final itemKeys = _itemGroupKeys(item, secById, catById);
    return itemKeys.any(_selectedGroupKeys.contains);
  }

  List<_ShortageDraftRow> _computeGroupFilteredRows(
    List<Section> sections,
    List<ItemCategory> categories,
  ) {
    if (_selectedGroupKeys.isEmpty) return _rows;
    final secById = <int, Section>{
      for (final s in sections)
        if (s.id != null) s.id!: s,
    };
    final catById = <int, ItemCategory>{
      for (final c in categories)
        if (c.id != null) c.id!: c,
    };
    return _rows
        .where((r) => _matchesSelectedGroups(r.item, secById, catById))
        .toList();
  }

  List<_ShortageDraftRow> _computeVisibleRows(
    List<Section> sections,
    List<ItemCategory> categories,
  ) {
    final groupRows = _computeGroupFilteredRows(sections, categories);
    return groupRows.where((r) {
      if (_filterTab == 1) return r.item.quantity <= 0;
      if (_filterTab == 2) return r.item.quantity > 0;
      return true;
    }).toList();
  }

  List<_ShortageDraftRow> _computeSelectedRows(
    List<Section> sections,
    List<ItemCategory> categories,
  ) {
    final visible = _computeVisibleRows(sections, categories);
    return visible.where((r) => r.selected && r.requiredQty > 0).toList();
  }

  String _selectedGroupsTitle(List<_ShortageGroupOption> options) {
    if (_selectedGroupKeys.isEmpty) return '';
    final labels = options
        .where((o) => _selectedGroupKeys.contains(o.key))
        .map((o) => o.label)
        .toList();
    return labels.join(' ، ');
  }

  Future<void> _promptEditRequiredQty(_ShortageDraftRow row) async {
    final ctrl = TextEditingController(
      text: row.requiredQty == row.requiredQty.roundToDouble()
          ? row.requiredQty.toStringAsFixed(0)
          : row.requiredQty.toStringAsFixed(2),
    );
    final res = await showDialog<double>(
      context: context,
      builder: (dCtx) => AlertDialog(
        title: Text('الكمية المطلوبة — ${row.item.name}'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: InputDecoration(
            labelText: 'الكمية المطلوبة للطلب (${row.item.unit})',
            border: const OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dCtx),
            child: Text(dCtx.tr('إلغاء')),
          ),
          FilledButton(
            onPressed: () {
              final v = double.tryParse(ctrl.text.trim());
              Navigator.pop(dCtx, v);
            },
            child: Text(dCtx.tr('تطبيق')),
          ),
        ],
      ),
    );
    if (res != null && res > 0 && mounted) {
      setState(() {
        row.requiredQty = res;
        row.selected = true;
      });
    }
  }

  Future<String> _resolvePrintedBy(Map<String, String> st) async {
    final candidates = <String?>[
      ref.read(currentUserProvider).valueOrNull?.name,
      ref.read(ownerDisplayNameProvider).valueOrNull,
      st['profile.owner_name'],
      st['user.name'],
      st['sync.deviceName'],
      st['account.name'],
      st['businessOwner'],
    ];
    for (final c in candidates) {
      final clean = (c ?? '').trim();
      if (clean.isNotEmpty) return clean;
    }
    try {
      final ownerName = await ref.read(ownerDisplayNameProvider.future);
      if (ownerName.trim().isNotEmpty) return ownerName.trim();
    } catch (_) {}
    return 'المستخدم';
  }

  Future<void> _exportAsImage(
    List<_ShortageDraftRow> picked,
    String groupsTitle,
  ) async {
    if (picked.isEmpty) {
      showSnack(context, 'اختر صنفاً واحداً على الأقل لتصدير القائمة',
          error: true);
      return;
    }
    setState(() => _busyImage = true);
    try {
      final st = await ref.read(repoProvider).settings();
      final orgName =
          (st['businessName'] ?? st['org.name'] ?? 'المتجر').trim();
      final printedBy = await _resolvePrintedBy(st);
      final bytes = await _renderShortagesImage(
        orgName: orgName,
        rows: picked,
        date: DateTime.now(),
        groupsLabel: groupsTitle,
        printedBy: printedBy,
      );
      final dir = await getTemporaryDirectory();
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final file = File('${dir.path}/shortages_$stamp.png');
      await file.writeAsBytes(bytes, flush: true);

      try {
        final docDir = await getApplicationDocumentsDirectory();
        final savedCopy = File('${docDir.path}/shortages_$stamp.png');
        await savedCopy.writeAsBytes(bytes, flush: true);
      } catch (_) {}

      final formattedGroups = _formatShortagesGroupsHeader(groupsTitle);
      await Share.shareXFiles(
        [XFile(file.path, mimeType: 'image/png')],
        subject: 'قائمة النواقص — $orgName',
        text: formattedGroups.isEmpty
            ? 'قائمة نواقص المخزون ($orgName) - ${Fmt.date(DateTime.now())}'
            : 'قائمة نواقص المخزون ($orgName — $formattedGroups) - ${Fmt.date(DateTime.now())}',
      );
      if (mounted) {
        showSnack(context, '✅ تم تجهيز وحفظ صورة قائمة النواقص بنجاح');
      }
    } catch (e) {
      if (mounted) {
        showSnack(context, 'تعذر حفظ صورة النواقص: $e', error: true);
      }
    } finally {
      if (mounted) setState(() => _busyImage = false);
    }
  }

  Future<void> _exportAsPdf(
    List<_ShortageDraftRow> picked,
    String groupsTitle,
  ) async {
    if (picked.isEmpty) {
      showSnack(context, 'اختر صنفاً واحداً على الأقل لتصدير ملف PDF',
          error: true);
      return;
    }
    setState(() => _busyPdf = true);
    try {
      final st = await ref.read(repoProvider).settings();
      final orgName =
          (st['businessName'] ?? st['org.name'] ?? 'المتجر').trim();
      final printedBy = await _resolvePrintedBy(st);
      final pdfBytes = await _buildShortagesPdf(
        orgName: orgName,
        rows: picked,
        date: DateTime.now(),
        groupsLabel: groupsTitle,
        printedBy: printedBy,
      );
      final stamp = DateTime.now().millisecondsSinceEpoch;
      final filename = 'shortages_$stamp.pdf';

      try {
        final docDir = await getApplicationDocumentsDirectory();
        final savedPdf = File('${docDir.path}/$filename');
        await savedPdf.writeAsBytes(pdfBytes, flush: true);
      } catch (_) {}

      await Printing.sharePdf(
        bytes: pdfBytes,
        filename: filename,
      );
      if (mounted) {
        showSnack(context, '✅ تم إنشاء ملف PDF لقائمة النواقص بنجاح');
      }
    } catch (e) {
      if (mounted) {
        showSnack(context, 'تعذر إنشاء ملف PDF: $e', error: true);
      }
    } finally {
      if (mounted) setState(() => _busyPdf = false);
    }
  }

  Widget _buildFilterChip({
    required int index,
    required String label,
    required Color activeColor,
  }) {
    final selected = _filterTab == index;
    return Expanded(
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: () => setState(() => _filterTab = index),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 6),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected
                ? activeColor.withValues(alpha: 0.14)
                : AppColors.surfaceOf(context),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: selected ? activeColor : AppColors.borderOf(context),
              width: selected ? 1.4 : 1.0,
            ),
          ),
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: selected ? FontWeight.w900 : FontWeight.w700,
              color: selected ? activeColor : AppColors.text2Of(context),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final itemsAsync = ref.watch(itemsProvider);
    final sections = ref.watch(sectionsProvider).valueOrNull ?? const <Section>[];
    final categories =
        ref.watch(itemCategoriesProvider).valueOrNull ?? const <ItemCategory>[];
    final allItems = itemsAsync.valueOrNull ?? const <Item>[];
    _initRows(allItems);

    final groupOptions = _buildGroupOptions(sections, categories);
    final groupRows = _computeGroupFilteredRows(sections, categories);
    final outCount = groupRows.where((r) => r.item.quantity <= 0).length;
    final lowCount = groupRows.where((r) => r.item.quantity > 0).length;
    final visibleRows = _computeVisibleRows(sections, categories);
    final selectedRows = _computeSelectedRows(sections, categories);
    final groupsTitle = _selectedGroupsTitle(groupOptions);

    final existingIds = _rows.map((r) => r.item.id).toSet();
    final extraCandidates = _searchAddQuery.trim().isEmpty
        ? const <Item>[]
        : allItems
            .where((it) =>
                !it.isDeleted &&
                !existingIds.contains(it.id) &&
                it.name
                    .toLowerCase()
                    .contains(_searchAddQuery.trim().toLowerCase()))
            .take(8)
            .toList();

    return Padding(
      padding: EdgeInsets.only(
        left: 14,
        right: 14,
        top: 12,
        bottom: MediaQuery.viewInsetsOf(context).bottom + 14,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // رأس النافذة (يُخفى في الصفحة الكاملة لأن AppBar يغني عنه)
          if (!widget.fullPage) ...[
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0xFFD97706).withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Icon(
                  Icons.assignment_late_outlined,
                  color: Color(0xFFD97706),
                  size: 21,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'قائمة النواقص المرتبة وطلب البضاعة',
                      style: TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    Text(
                      'اختر قسماً أو عدة أقسام معاً لتصديرها كصورة أو PDF مخصص',
                      style: TextStyle(
                        fontSize: 11,
                        color: AppColors.text2Of(context),
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close_rounded),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ] else
            const SizedBox(height: 2),

          // شريط فلاتر الأقسام والفئات (متعدد الاختيار Multi-Select Category/Section Chips)
          if (groupOptions.isNotEmpty) ...[
            SizedBox(
              height: 36,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(left: 6),
                    child: FilterChip(
                      selected: _selectedGroupKeys.isEmpty,
                      showCheckmark: false,
                      visualDensity: VisualDensity.compact,
                      avatar: Icon(
                        Icons.apps_rounded,
                        size: 15,
                        color: _selectedGroupKeys.isEmpty
                            ? AppColors.primaryOf(context)
                            : AppColors.text2Of(context),
                      ),
                      label: Text(
                        'كل الأقسام (${_rows.length})',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: _selectedGroupKeys.isEmpty
                              ? FontWeight.w900
                              : FontWeight.w700,
                        ),
                      ),
                      onSelected: (_) =>
                          setState(() => _selectedGroupKeys.clear()),
                    ),
                  ),
                  for (final opt in groupOptions)
                    Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: FilterChip(
                        selected: _selectedGroupKeys.contains(opt.key),
                        visualDensity: VisualDensity.compact,
                        label: Text(
                          '${opt.label} (${opt.count})',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: _selectedGroupKeys.contains(opt.key)
                                ? FontWeight.w900
                                : FontWeight.w700,
                          ),
                        ),
                        onSelected: (sel) {
                          setState(() {
                            if (sel) {
                              _selectedGroupKeys.add(opt.key);
                            } else {
                              _selectedGroupKeys.remove(opt.key);
                            }
                          });
                        },
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 8),
          ],

          // تبويبات الفلترة السريعة داخل قائمة النواقص
          Row(
            children: [
              _buildFilterChip(
                index: 0,
                label: 'الكل (${groupRows.length})',
                activeColor: AppColors.primaryOf(context),
              ),
              const SizedBox(width: 6),
              _buildFilterChip(
                index: 1,
                label: 'نافدة ($outCount)',
                activeColor: AppColors.dangerOf(context),
              ),
              const SizedBox(width: 6),
              _buildFilterChip(
                index: 2,
                label: 'تحت الحد ($lowCount)',
                activeColor: const Color(0xFFD97706),
              ),
            ],
          ),
          const SizedBox(height: 8),

          // حقل بحث سريع لإضافة أي صنف إضافي للقائمة
          TextField(
            decoration: InputDecoration(
              isDense: true,
              hintText: context.tr('ابحث لإضافة صنف آخر إلى قائمة النواقص...'),
              prefixIcon: const Icon(Icons.add_shopping_cart_rounded, size: 19),
              suffixIcon: _searchAddQuery.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.clear, size: 18),
                      onPressed: () => setState(() => _searchAddQuery = ''),
                    ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
            onChanged: (v) => setState(() => _searchAddQuery = v),
          ),
          if (extraCandidates.isNotEmpty)
            Container(
              margin: const EdgeInsets.only(top: 6),
              constraints: const BoxConstraints(maxHeight: 140),
              decoration: BoxDecoration(
                color: AppColors.surfaceOf(context),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: AppColors.borderOf(context)),
              ),
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: extraCandidates.length,
                itemBuilder: (_, i) {
                  final it = extraCandidates[i];
                  return ListTile(
                    dense: true,
                    title: Text(
                      it.name,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    subtitle: Text(
                      'المتوفر: ${Fmt.qty(it.quantity)} ${it.unit} • حد التنبيه: ${Fmt.qty(it.minQuantity)}',
                      style: const TextStyle(fontSize: 11.5),
                    ),
                    trailing: FilledButton.tonalIcon(
                      onPressed: () {
                        setState(() {
                          _rows.add(
                            _ShortageDraftRow(
                              item: it,
                              selected: true,
                              requiredQty:
                                  it.minQuantity > 0 ? it.minQuantity : 5,
                            ),
                          );
                          _sortRows();
                          _searchAddQuery = '';
                        });
                      },
                      icon: const Icon(Icons.add, size: 16),
                      label: Text(context.tr('إضافة')),
                    ),
                  );
                },
              ),
            ),

          const SizedBox(height: 4),
          // شريط تحديد الكل / الإحصائية
          Row(
            children: [
              Expanded(
                child: Text(
                  groupsTitle.isEmpty
                      ? 'الأصناف المحددة: ${selectedRows.length} من ${visibleRows.length}'
                      : 'المحدد (${selectedRows.length}/${visibleRows.length}) • ${_formatShortagesGroupsHeader(groupsTitle)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              TextButton.icon(
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: () {
                  final allSelected =
                      visibleRows.isNotEmpty && visibleRows.every((r) => r.selected);
                  setState(() {
                    for (final r in visibleRows) {
                      r.selected = !allSelected;
                    }
                  });
                },
                icon: Icon(
                  visibleRows.isNotEmpty && visibleRows.every((r) => r.selected)
                      ? Icons.deselect_outlined
                      : Icons.select_all_rounded,
                  size: 17,
                ),
                label: Text(
                  visibleRows.isNotEmpty && visibleRows.every((r) => r.selected)
                      ? 'إلغاء تحديد الكل'
                      : 'تحديد الكل',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),

          // قائمة الأصناف الناقصة المرتبة والمرقمة
          Expanded(
            child: visibleRows.isEmpty
                ? const EmptyState(
                    icon: Icons.inventory_rounded,
                    title: 'لا توجد أصناف ضمن هذا التصنيف',
                    message:
                        'يمكنك تغيير فلتر الأقسام أعلاه أو البحث لإضافة صنف ترغب بطلبه.',
                  )
                : ListView.separated(
                    itemCount: visibleRows.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 6),
                    itemBuilder: (context, index) {
                      final r = visibleRows[index];
                      final it = r.item;
                      final isOut = it.quantity <= 0;
                      final statusColor = isOut
                          ? AppColors.dangerOf(context)
                          : const Color(0xFFD97706);
                      final statusLabel =
                          isOut ? 'نفدت الكمية' : 'تحت حد التنبيه';

                      return Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 8),
                        decoration: BoxDecoration(
                          color: r.selected
                              ? AppColors.surfaceOf(context)
                              : AppColors.surfaceOf(context)
                                  .withValues(alpha: 0.5),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: r.selected
                                ? statusColor.withValues(alpha: 0.45)
                                : AppColors.borderOf(context),
                          ),
                        ),
                        child: Row(
                          children: [
                            // رقم تسلسلي مرتب (#1, #2, ...)
                            Container(
                              width: 26,
                              height: 26,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: statusColor.withValues(alpha: 0.14),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                '${index + 1}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w900,
                                  color: statusColor,
                                ),
                              ),
                            ),
                            Checkbox(
                              value: r.selected,
                              visualDensity: VisualDensity.compact,
                              onChanged: (v) =>
                                  setState(() => r.selected = v ?? false),
                            ),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  // (3.98.34) اسم الصنف يأخذ السطر بالكامل بلا شارة تزاحمه.
                                  Text(
                                    it.name,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w800,
                                      fontSize: 13,
                                      height: 1.2,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  // (3.98.34) شارة الحالة مدمجة في السطر السفلي
                                  // بجوار بيانات المتوفر وحد التنبيه.
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          'المتوفر: ${Fmt.qty(it.quantity)} ${it.unit}  •  حد التنبيه: ${Fmt.qty(it.minQuantity)} ${it.unit}',
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 10.5,
                                            fontWeight: it.quantity < 0
                                                ? FontWeight.w800
                                                : FontWeight.w600,
                                            color: it.quantity < 0
                                                ? const Color(0xFFDC2626)
                                                : AppColors.text2Of(context),
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 4),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 5, vertical: 1.5),
                                        decoration: BoxDecoration(
                                          color: statusColor.withValues(
                                              alpha: 0.12),
                                          borderRadius:
                                              BorderRadius.circular(5),
                                        ),
                                        child: Text(
                                          statusLabel,
                                          style: TextStyle(
                                            fontSize: 9,
                                            fontWeight: FontWeight.w800,
                                            color: statusColor,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 6),
                            // التحكم بالكمية المطلوبة للطلب
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                Text(
                                  context.tr('المطلوب'),
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    color: AppColors.text3Of(context),
                                  ),
                                ),
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    IconButton(
                                      visualDensity: VisualDensity.compact,
                                      iconSize: 18,
                                      icon: const Icon(
                                          Icons.remove_circle_outline),
                                      onPressed: () {
                                        if (r.requiredQty > 1) {
                                          setState(() => r.requiredQty -= 1);
                                        }
                                      },
                                    ),
                                    InkWell(
                                      borderRadius: BorderRadius.circular(6),
                                      onTap: () => _promptEditRequiredQty(r),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 8, vertical: 3),
                                        decoration: BoxDecoration(
                                          color: AppColors.primaryOf(context)
                                              .withValues(alpha: 0.10),
                                          borderRadius:
                                              BorderRadius.circular(6),
                                        ),
                                        child: Text(
                                          Fmt.qty(r.requiredQty),
                                          style: TextStyle(
                                            fontWeight: FontWeight.w900,
                                            fontSize: 13,
                                            color: AppColors.primaryOf(context),
                                          ),
                                        ),
                                      ),
                                    ),
                                    IconButton(
                                      visualDensity: VisualDensity.compact,
                                      iconSize: 18,
                                      icon:
                                          const Icon(Icons.add_circle_outline),
                                      onPressed: () =>
                                          setState(() => r.requiredQty += 1),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),

          const SizedBox(height: 10),
          // أزرار الحفظ والمشاركة (كصورة PNG أو كملف PDF)
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    backgroundColor: const Color(0xFF0F3E78),
                    foregroundColor: Colors.white,
                  ),
                  onPressed: (_busyImage || _busyPdf)
                      ? null
                      : () => _exportAsImage(selectedRows, groupsTitle),
                  icon: _busyImage
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Icon(Icons.image_outlined, size: 20),
                  label: Text(
                    context.tr('حفظ كصورة (PNG)'),
                    style: const TextStyle(
                        fontWeight: FontWeight.w900, fontSize: 13),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: FilledButton.icon(
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    backgroundColor: const Color(0xFFB91C1C),
                    foregroundColor: Colors.white,
                  ),
                  onPressed: (_busyImage || _busyPdf)
                      ? null
                      : () => _exportAsPdf(selectedRows, groupsTitle),
                  icon: _busyPdf
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Icon(Icons.picture_as_pdf_outlined, size: 20),
                  label: Text(
                    context.tr('حفظ كملف PDF'),
                    style: const TextStyle(
                        fontWeight: FontWeight.w900, fontSize: 13),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// تنسيق عنوان الأقسام في ترويسة النواقص:
/// - إذا كان قسماً واحداً فقط (مثل "الصيانة"): يعرض "قسم الصيانة" (وليس "القسم الصيانة" أو "الأقسام: الصيانة").
/// - إذا كانت عدة أقسام: يعرض "الأقسام: ...".
String _formatShortagesGroupsHeader(String groupsLabel) {
  final clean = PdfFonts.sanitize(groupsLabel).trim();
  if (clean.isEmpty) return '';
  final parts = clean
      .split(RegExp(r'[,،]'))
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toList();
  if (parts.isEmpty) return '';
  if (parts.length == 1) {
    final single = parts.first
        .replaceFirst(RegExp(r'^(الأقسام|القسم|قسم)\s*[:：-]?\s*'), '')
        .trim();
    return single.isEmpty ? '' : 'قسم $single';
  }
  return 'الأقسام: ${parts.join(' ، ')}';
}

const String _kAppBrandLabel = 'المحاسب - Al-Mohaseb';
const String _kSupportPhoneLabel = 'خدمة الدعم: +967774190040';

/// يولّد ملف PDF عربي متكامل لقائمة النواقص (مخصص للتاجر/المورد: يعرض المطلوب والوحدة فقط دون المتوفر وحد التنبيه والحالة).
Future<Uint8List> _buildShortagesPdf({
  required String orgName,
  required List<_ShortageDraftRow> rows,
  required DateTime date,
  String groupsLabel = '',
  String printedBy = '',
}) async {
  final theme = await PdfFonts.theme();
  final doc = pw.Document(theme: theme);
  final dateStr = Fmt.dateTime(date);
  final formattedGroups = _formatShortagesGroupsHeader(groupsLabel);
  final subtitleText = formattedGroups.isEmpty
      ? 'قائمة النواقص وطلب البضاعة'
      : 'قائمة النواقص وطلب البضاعة — $formattedGroups';
  final cleanPrintedBy = PdfFonts.sanitize(printedBy).trim().isEmpty
      ? 'المستخدم'
      : PdfFonts.sanitize(printedBy).trim();

  pw.MemoryImage? sysLogo;
  try {
    final bd = await rootBundle.load('assets/images/logo.png');
    sysLogo = pw.MemoryImage(bd.buffer.asUint8List());
  } catch (_) {}

  doc.addPage(
    pw.MultiPage(
      pageFormat: PdfPageFormat.a4,
      margin: const pw.EdgeInsets.all(28),
      textDirection: pw.TextDirection.rtl,
      header: (_) => PdfFonts.rtl(
        child: pw.Container(
          margin: const pw.EdgeInsets.only(bottom: 14),
          padding: const pw.EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: const pw.BoxDecoration(
            color: PdfColor.fromInt(0xFF0F3E78),
            borderRadius: pw.BorderRadius.all(pw.Radius.circular(8)),
          ),
          child: pw.Row(
            mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
            crossAxisAlignment: pw.CrossAxisAlignment.center,
            children: [
              // الجانب الأيمن: اسم المنشأة وعنوان القائمة وإجمالي الأصناف
              pw.Expanded(
                flex: 4,
                child: pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                  children: [
                    pw.Text(
                      orgName.isEmpty ? 'قائمة نواقص المخزون' : orgName,
                      style: pw.TextStyle(
                        color: PdfColors.white,
                        fontSize: 15,
                        fontWeight: pw.FontWeight.bold,
                      ),
                    ),
                    pw.SizedBox(height: 3),
                    pw.Text(
                      subtitleText,
                      style: const pw.TextStyle(
                        color: PdfColors.white,
                        fontSize: 10.5,
                      ),
                    ),
                    pw.SizedBox(height: 3),
                    pw.Text(
                      'إجمالي الأصناف: ${rows.length}',
                      style: pw.TextStyle(
                        color: PdfColors.amber200,
                        fontSize: 10.5,
                        fontWeight: pw.FontWeight.bold,
                      ),
                    ),
                  ],
                ),
              ),
              // وسط أعلى الصفحة: شعار النظام نفسه والاسم تحته
              pw.Expanded(
                flex: 3,
                child: pw.Column(
                  mainAxisSize: pw.MainAxisSize.min,
                  crossAxisAlignment: pw.CrossAxisAlignment.center,
                  children: [
                    if (sysLogo != null)
                      pw.Container(
                        width: 36,
                        height: 36,
                        padding: const pw.EdgeInsets.all(3),
                        decoration: const pw.BoxDecoration(
                          color: PdfColors.white,
                          borderRadius:
                              pw.BorderRadius.all(pw.Radius.circular(8)),
                        ),
                        child: pw.Image(sysLogo, fit: pw.BoxFit.contain),
                      ),
                    pw.SizedBox(height: 3),
                    pw.Text(
                      'المحاسب',
                      textAlign: pw.TextAlign.center,
                      style: pw.TextStyle(
                        color: PdfColors.white,
                        fontSize: 10,
                        fontWeight: pw.FontWeight.bold,
                      ),
                    ),
                  ],
                ),
              ),
              // جانب الصفحة (الأيسر): اسم التطبيق بالعربية والإنجليزية ورقم خدمة الدعم والتاريخ بخط صغير ومناسب
              pw.Expanded(
                flex: 4,
                child: pw.Column(
                  crossAxisAlignment: pw.CrossAxisAlignment.end,
                  children: [
                    pw.Text(
                      _kAppBrandLabel,
                      style: pw.TextStyle(
                        color: PdfColors.amber100,
                        fontSize: 9,
                        fontWeight: pw.FontWeight.bold,
                      ),
                    ),
                    pw.SizedBox(height: 2),
                    pw.Text(
                      _kSupportPhoneLabel,
                      style: const pw.TextStyle(
                        color: PdfColors.white,
                        fontSize: 8.5,
                      ),
                    ),
                    pw.SizedBox(height: 3),
                    pw.Text(
                      'التاريخ: $dateStr',
                      style: const pw.TextStyle(
                        color: PdfColors.grey200,
                        fontSize: 8.5,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      build: (_) => [
        PdfFonts.rtl(
          child: pw.Table(
            border: pw.TableBorder.all(
              color: const PdfColor.fromInt(0xFFCBD5E1),
              width: 0.7,
            ),
            columnWidths: const {
              0: pw.FlexColumnWidth(1.3), // الوحدة
              1: pw.FlexColumnWidth(1.4), // المطلوب
              2: pw.FlexColumnWidth(4.2), // اسم الصنف
              3: pw.FixedColumnWidth(32), // م
            },
            children: [
              pw.TableRow(
                decoration: const pw.BoxDecoration(
                  color: PdfColor.fromInt(0xFFF1F5F9),
                ),
                children: [
                  _pdfCell('الوحدة', bold: true),
                  _pdfCell('المطلوب', bold: true),
                  _pdfCell('اسم الصنف', bold: true, alignRight: true),
                  _pdfCell('م', bold: true),
                ],
              ),
              for (var i = 0; i < rows.length; i++)
                pw.TableRow(
                  decoration: pw.BoxDecoration(
                    color: i.isEven
                        ? PdfColors.white
                        : const PdfColor.fromInt(0xFFF8FAFC),
                  ),
                  children: [
                    _pdfCell(rows[i].item.unit),
                    _pdfCell(
                      Fmt.qty(rows[i].requiredQty),
                      bold: true,
                      color: const PdfColor.fromInt(0xFF0F3E78),
                    ),
                    _pdfCell(PdfFonts.sanitize(rows[i].item.name),
                        bold: true, alignRight: true),
                    _pdfCell('${i + 1}'),
                  ],
                ),
            ],
          ),
        ),
        pw.SizedBox(height: 12),
        PdfFonts.rtl(
          child: pw.Container(
            padding:
                const pw.EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: const pw.BoxDecoration(
              color: PdfColor.fromInt(0xFFF8FAFC),
              borderRadius: pw.BorderRadius.all(pw.Radius.circular(6)),
            ),
            child: pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              children: [
                pw.Text(
                  'تمت الطباعة بواسطة : $cleanPrintedBy',
                  style: pw.TextStyle(
                    fontSize: 10,
                    fontWeight: pw.FontWeight.bold,
                    color: const PdfColor.fromInt(0xFF1E293B),
                  ),
                ),
                pw.Text(
                  '$_kAppBrandLabel  •  $_kSupportPhoneLabel',
                  style: const pw.TextStyle(
                    fontSize: 8.5,
                    color: PdfColor.fromInt(0xFF64748B),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    ),
  );

  return doc.save();
}

pw.Widget _pdfCell(
  String text, {
  bool bold = false,
  bool alignRight = false,
  PdfColor? color,
}) =>
    pw.Padding(
      padding: const pw.EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      child: pw.Text(
        text,
        textAlign: alignRight ? pw.TextAlign.right : pw.TextAlign.center,
        textDirection: pw.TextDirection.rtl,
        style: pw.TextStyle(
          fontSize: 10,
          fontWeight: bold ? pw.FontWeight.bold : pw.FontWeight.normal,
          color: color ?? const PdfColor.fromInt(0xFF0F172A),
        ),
      ),
    );

/// يرسم صورة عالية الدقة (PNG) لقائمة النواقص باللغة العربية (يعرض المطلوب والوحدة فقط دون المتوفر وحد التنبيه والحالة).
Future<Uint8List> _renderShortagesImage({
  required String orgName,
  required List<_ShortageDraftRow> rows,
  required DateTime date,
  String groupsLabel = '',
  String printedBy = '',
}) async {
  const double width = 860;
  const double headerHeight = 132;
  const double tableHeaderHeight = 46;
  const double rowHeight = 46;
  const double footerHeight = 64;
  const double pad = 24;

  final double totalHeight = headerHeight +
      tableHeaderHeight +
      (rows.length * rowHeight) +
      footerHeight +
      (pad * 2);

  ui.Image? sysLogoImage;
  try {
    final bd = await rootBundle.load('assets/images/logo.png');
    final codec = await ui.instantiateImageCodec(
      bd.buffer.asUint8List(),
      targetWidth: 96,
      targetHeight: 96,
    );
    final frame = await codec.getNextFrame();
    sysLogoImage = frame.image;
  } catch (_) {}

  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder, Rect.fromLTWH(0, 0, width, totalHeight));

  // خلفية بيضاء كاملة
  canvas.drawRect(
    Rect.fromLTWH(0, 0, width, totalHeight),
    Paint()..color = const Color(0xFFF8FAFC),
  );

  // ترويسة كحلية
  final headerRect = RRect.fromRectAndRadius(
    const Rect.fromLTWH(pad, pad, width - pad * 2, headerHeight - 12),
    const Radius.circular(14),
  );
  canvas.drawRRect(
    headerRect,
    Paint()..color = const Color(0xFF0F3E78),
  );

  // 1) وسط أعلى الصفحة: شعار النظام نفسه والاسم تحته ("المحاسب")
  const double centerBoxW = 140;
  const double centerBoxX = (width - centerBoxW) / 2;
  if (sysLogoImage != null) {
    final logoBgRect = RRect.fromRectAndRadius(
      const Rect.fromLTWH((width - 50) / 2, pad + 12, 50, 50),
      const Radius.circular(12),
    );
    canvas.drawRRect(logoBgRect, Paint()..color = Colors.white);
    paintImage(
      canvas: canvas,
      rect: const Rect.fromLTWH((width - 42) / 2, pad + 16, 42, 42),
      image: sysLogoImage,
      fit: BoxFit.contain,
    );
  }
  _drawCanvasText(
    canvas,
    text: 'المحاسب',
    x: centerBoxX,
    y: pad + 68,
    maxWidth: centerBoxW,
    fontSize: 15,
    fontWeight: FontWeight.w900,
    color: Colors.white,
    align: TextAlign.center,
  );
  _drawCanvasText(
    canvas,
    text: 'Al-Mohaseb',
    x: centerBoxX,
    y: pad + 88,
    maxWidth: centerBoxW,
    fontSize: 11,
    fontWeight: FontWeight.w700,
    color: const Color(0xFFFDE68A),
    align: TextAlign.center,
  );

  // 2) الجانب الأيمن من الترويسة: اسم المنشأة + قسم النواقص + إجمالي الأصناف
  const double sideColW = (width - pad * 2 - centerBoxW) / 2 - 16;
  const double rightColX = width - pad - 16 - sideColW;
  _drawCanvasText(
    canvas,
    text: orgName.isEmpty ? 'قائمة نواقص المخزون' : orgName,
    x: rightColX,
    y: pad + 16,
    maxWidth: sideColW,
    fontSize: 20,
    fontWeight: FontWeight.w900,
    color: Colors.white,
    align: TextAlign.right,
  );
  final formattedGroups = _formatShortagesGroupsHeader(groupsLabel);
  final subHeader = formattedGroups.isEmpty
      ? 'قائمة النواقص وطلب البضاعة'
      : 'قائمة النواقص وطلب البضاعة — $formattedGroups';
  _drawCanvasText(
    canvas,
    text: subHeader,
    x: rightColX,
    y: pad + 50,
    maxWidth: sideColW,
    fontSize: 13.5,
    fontWeight: FontWeight.w700,
    color: Colors.white,
    align: TextAlign.right,
  );
  _drawCanvasText(
    canvas,
    text: 'إجمالي الأصناف: ${rows.length}',
    x: rightColX,
    y: pad + 78,
    maxWidth: sideColW,
    fontSize: 13.5,
    fontWeight: FontWeight.w800,
    color: const Color(0xFFFDE68A),
    align: TextAlign.right,
  );

  // 3) جانب الصفحة (الجانب الأيسر من الترويسة): اسم التطبيق بالعربية والإنجليزية ورقم جوال خدمة الدعم والتاريخ بخط صغير ومناسب
  const double leftColX = pad + 16;
  _drawCanvasText(
    canvas,
    text: _kAppBrandLabel,
    x: leftColX,
    y: pad + 18,
    maxWidth: sideColW,
    fontSize: 12.5,
    fontWeight: FontWeight.w800,
    color: const Color(0xFFFDE68A),
    align: TextAlign.left,
  );
  _drawCanvasText(
    canvas,
    text: _kSupportPhoneLabel,
    x: leftColX,
    y: pad + 44,
    maxWidth: sideColW,
    fontSize: 11.5,
    fontWeight: FontWeight.w700,
    color: Colors.white,
    align: TextAlign.left,
  );
  _drawCanvasText(
    canvas,
    text: 'التاريخ: ${Fmt.dateTime(date)}',
    x: leftColX,
    y: pad + 70,
    maxWidth: sideColW,
    fontSize: 11.5,
    fontWeight: FontWeight.w600,
    color: const Color(0xFFE2E8F0),
    align: TextAlign.left,
  );

  double y = pad + headerHeight;

  // ترويسة الجدول
  const tableWidth = width - pad * 2;
  canvas.drawRRect(
    RRect.fromRectAndCorners(
      Rect.fromLTWH(pad, y, tableWidth, tableHeaderHeight),
      topLeft: const Radius.circular(10),
      topRight: const Radius.circular(10),
    ),
    Paint()..color = const Color(0xFFE2E8F0),
  );

  // أعمدة الجدول من اليمين إلى اليسار:
  // م (56) | اسم الصنف (466) | المطلوب (150) | الوحدة (140)
  final cols = <({String title, double w})>[
    (title: 'م', w: 56),
    (title: 'اسم الصنف', w: 466),
    (title: 'المطلوب', w: 150),
    (title: 'الوحدة', w: 140),
  ];

  double colRight = width - pad;
  for (final col in cols) {
    final colLeft = colRight - col.w;
    _drawCanvasText(
      canvas,
      text: col.title,
      x: colLeft + 6,
      y: y + 12,
      maxWidth: col.w - 12,
      fontSize: 13.5,
      fontWeight: FontWeight.w900,
      color: const Color(0xFF0F172A),
      align: col.title == 'اسم الصنف' ? TextAlign.right : TextAlign.center,
    );
    colRight = colLeft;
  }

  y += tableHeaderHeight;

  for (var i = 0; i < rows.length; i++) {
    final r = rows[i];
    final rowBg = i.isEven ? Colors.white : const Color(0xFFF1F5F9);
    canvas.drawRect(
      Rect.fromLTWH(pad, y, tableWidth, rowHeight),
      Paint()..color = rowBg,
    );
    canvas.drawLine(
      Offset(pad, y + rowHeight),
      Offset(width - pad, y + rowHeight),
      Paint()
        ..color = const Color(0xFFCBD5E1)
        ..strokeWidth = 1,
    );

    final values = <String>[
      '${i + 1}',
      PdfFonts.sanitize(r.item.name),
      Fmt.qty(r.requiredQty),
      r.item.unit,
    ];

    double cRight = width - pad;
    for (var c = 0; c < cols.length; c++) {
      final w = cols[c].w;
      final cLeft = cRight - w;
      final isName = c == 1;
      final isReq = c == 2;
      Color txtColor = const Color(0xFF1E293B);
      if (isReq) txtColor = const Color(0xFF0F3E78);

      _drawCanvasText(
        canvas,
        text: values[c],
        x: cLeft + 6,
        y: y + 12,
        maxWidth: w - 12,
        fontSize: 13.5,
        fontWeight: (isName || isReq) ? FontWeight.w800 : FontWeight.w600,
        color: txtColor,
        align: isName ? TextAlign.right : TextAlign.center,
      );
      cRight = cLeft;
    }

    y += rowHeight;
  }

  // تحت الجداول: تمت الطباعة بواسطة + اسم التطبيق وخدمة الدعم
  final cleanPrintedBy = PdfFonts.sanitize(printedBy).trim().isEmpty
      ? 'المستخدم'
      : PdfFonts.sanitize(printedBy).trim();
  _drawCanvasText(
    canvas,
    text: 'تمت الطباعة بواسطة : $cleanPrintedBy',
    x: pad + 8,
    y: y + 12,
    maxWidth: tableWidth / 2 - 12,
    fontSize: 13.5,
    fontWeight: FontWeight.w800,
    color: const Color(0xFF0F172A),
    align: TextAlign.left,
  );
  _drawCanvasText(
    canvas,
    text: '$_kAppBrandLabel  •  $_kSupportPhoneLabel',
    x: pad + tableWidth / 2,
    y: y + 13,
    maxWidth: tableWidth / 2 - 8,
    fontSize: 11.5,
    fontWeight: FontWeight.w700,
    color: const Color(0xFF64748B),
    align: TextAlign.right,
  );

  final picture = recorder.endRecording();
  final img = await picture.toImage(width.toInt(), totalHeight.ceil());
  final byteData = await img.toByteData(format: ui.ImageByteFormat.png);
  return byteData!.buffer.asUint8List();
}

void _drawCanvasText(
  Canvas canvas, {
  required String text,
  required double x,
  required double y,
  required double maxWidth,
  required double fontSize,
  required FontWeight fontWeight,
  required Color color,
  TextAlign align = TextAlign.right,
  TextDirection textDirection = TextDirection.rtl,
}) {
  // (3.98.34) تنظيف أي محارف تحكم/رموز غير مدعومة قبل الرسم على الصورة
  // كي لا تظهر مربعات أو ⍰ في أسماء الأصناف والعناوين.
  final safeText = PdfFonts.sanitize(text);
  final tp = TextPainter(
    text: TextSpan(
      text: safeText,
      style: TextStyle(
        fontSize: fontSize,
        fontWeight: fontWeight,
        color: color,
        fontFamily: 'AppNaskh',
      ),
    ),
    textDirection: textDirection,
    textAlign: align,
    maxLines: 1,
    ellipsis: '…',
  )..layout(minWidth: maxWidth, maxWidth: maxWidth);
  tp.paint(canvas, Offset(x, y));
}


