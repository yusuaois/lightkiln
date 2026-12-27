import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import '../../core/theme/app_colors.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import '../../screens/settings_screen.dart';
import '../../state/providers.dart';
import '../app/file_name_text.dart';
import '../export/export_queue_panel.dart';
import '../tether/camera_shutter_button.dart';

class DevelopTopBar extends ConsumerWidget {
  final VoidCallback onExport;
  final VoidCallback onSync;
  final VoidCallback? onHdrMerge;
  final VoidCallback onTetherFolder;
  final VoidCallback onTetherCamera;
  final VoidCallback onStopTether;
  final VoidCallback onAI;
  final VoidCallback onAILongPress;

  /// 右端空着的地方写当前照片的文件名。竖的布局里不写，它在信息栏上
  final bool showFileName;

  const DevelopTopBar({
    super.key,
    required this.onExport,
    required this.onSync,
    this.onHdrMerge,
    required this.onTetherFolder,
    required this.onTetherCamera,
    required this.onStopTether,
    required this.onAI,
    required this.onAILongPress,
    this.showFileName = false,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final _ = ref.listen(historyPanelProvider, (_, _) {});
    final path = showFileName ? ref.watch(activeFilePathProvider) : null;
    final image = ref.watch(imageNotifierProvider).value;
    final shaders = ref.watch(shaderRegistryProvider).value;

    final hasImage = image != null && shaders != null;
    final isVertical = MediaQuery.of(context).size.shortestSide < 600;
    final primary = Theme.of(context).colorScheme.primary;
    final onSurfaceVariant = Theme.of(context).colorScheme.onSurfaceVariant;

    final actions = _buildToolActions(context, ref, hasImage, primary);

    // 自己一层：预览区每帧重画（加载时转圈、渲染结果到了）不连带重画顶栏
    return RepaintBoundary(
      child: Container(
        padding: EdgeInsets.symmetric(
          horizontal: isVertical ? 8 : 16,
          vertical: isVertical ? 3 : 8,
        ),
        decoration: const BoxDecoration(color: Colors.transparent),
        child: Row(
          children: [
            ..._buildLeadingWidgets(
              context,
              ref,
              hasImage,
              isVertical,
              primary,
              onSurfaceVariant,
            ),
            Expanded(
              child: LayoutBuilder(
                builder: (ctx, constraints) => _buildAdaptiveActions(
                  actions,
                  constraints.maxWidth,
                  isVertical,
                  path == null ? null : p.basename(path),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<_BarAction> _buildToolActions(
    BuildContext context,
    WidgetRef ref,
    bool hasImage,
    Color primary,
  ) {
    final session = ref.watch(tetherSessionNotifierProvider);
    final cameraState = ref.watch(cameraNotifierProvider);
    final selection = ref.watch(exportSelectionNotifierProvider);
    final shots = ref.watch(shotsNotifierProvider);

    return <_BarAction>[
      if (hasImage)
        _BarAction(
          icon: Icons.crop,
          tooltip: tr('crop'),
          menuKey: 'crop',
          onPressed: () => enterCropMode(ref),
          priority: 95,
        ),
      if (hasImage)
        _BarAction(
          icon: Icons.colorize,
          tooltip: tr('colorPicker'),
          menuKey: 'colorpicker',
          color: ref.watch(colorPickerModeProvider) ? primary : null,
          onPressed: () => ref.read(colorPickerModeProvider.notifier).toggle(),
          priority: 55,
        ),
      if (hasImage)
        _BarAction(
          icon: Icons.ios_share_rounded,
          tooltip: tr('export'),
          menuKey: 'export',
          onPressed: onExport,
          alwaysVisible: true,
          onLongPress: () => showExportQueue(context),
          priority: 100,
          badgeCount: ref.watch(exportQueuePendingCountProvider),
        ),
      if (hasImage && !selection.multiSelectMode)
        _BarAction(
          icon: Icons.checklist_rounded,
          tooltip: tr('multiSelect'),
          menuKey: 'multiselect',
          onPressed: shots.isEmpty
              ? null
              : () => ref
                    .read(exportSelectionNotifierProvider.notifier)
                    .toggleMode(),
          priority: 90,
        ),
      if (selection.multiSelectMode && selection.selectedPaths.length >= 2)
        _BarAction(
          icon: Icons.hdr_on,
          tooltip: tr('hdrMerge'),
          menuKey: 'hdr_merge',
          onPressed: onHdrMerge,
          priority: 85,
        ),
      if (selection.multiSelectMode && selection.selectedPaths.isNotEmpty)
        _BarAction(
          icon: Icons.sync,
          tooltip: tr('syncAdjustments'),
          menuKey: 'sync',
          onPressed: onSync,
          priority: 80,
        ),
      if (hasImage)
        _BarAction(
          icon: Icons.auto_awesome,
          tooltip: tr('aiColorSuggestionHint'),
          menuKey: 'ai',
          onPressed: onAI,
          onLongPress: onAILongPress,
          priority: 60,
        ),
      if (hasImage)
        _BarAction(
          icon: Icons.fullscreen,
          tooltip: tr('fullscreenPreviewBtnHint'),
          menuLabel: tr('fullscreenPreview'),
          menuKey: 'fullscreen',
          onPressed: () =>
              ref.read(fullscreenPreviewProvider.notifier).set(true),
          priority: 40,
        ),
      if (session == null)
        _BarAction(
          icon: Icons.cable_rounded,
          tooltip: tr('tetherFolderMonitor'),
          menuKey: 'tether_folder',
          onPressed: onTetherFolder,
          priority: 35,
        ),
      if (!cameraState.isActive && session == null)
        _BarAction(
          icon: Icons.photo_camera_outlined,
          tooltip: tr('tetherCamera'),
          menuKey: 'tether_camera',
          onPressed: onTetherCamera,
          priority: 30,
        ),
      _BarAction(
        icon: Icons.settings_outlined,
        tooltip: tr('settings'),
        menuKey: 'settings',
        onPressed: () => Navigator.of(
          context,
        ).push(MaterialPageRoute(builder: (_) => const SettingsScreen())),
        priority: 20,
        // 没开照片时首页上有那一块，不用再标
        dot: hasImage && ref.watch(updateProvider.select((s) => s is UpdateFound || s is UpdateReady || s is UpdateFailed)),
      ),
    ];
  }

  List<Widget> _buildLeadingWidgets(
    BuildContext context,
    WidgetRef ref,
    bool hasImage,
    bool isVertical,
    Color primary,
    Color onSurfaceVariant,
  ) {
    final cameraState = ref.watch(cameraNotifierProvider);
    final selection = ref.watch(exportSelectionNotifierProvider);
    final shots = ref.watch(shotsNotifierProvider);
    final canUndo = ref.watch(documentProvider.select((h) => h.canUndo));
    final canRedo = ref.watch(documentProvider.select((h) => h.canRedo));
    final notifier = ref.read(documentProvider.notifier);
    final filterActive = ref.watch(shotFilterProvider).isActive;
    final compareMode = ref.watch(compareViewModeProvider);

    return [
      if (hasImage)
        AnimatedSwitcher(
          duration: const Duration(milliseconds: 220),
          switchInCurve: Curves.easeInOut,
          switchOutCurve: Curves.easeInOut,
          child: selection.multiSelectMode
              ? Row(
                  key: const ValueKey('multi'),
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _iconBtn(
                      Icons.close,
                      tr('multiSelectExit'),
                      () => ref
                          .read(exportSelectionNotifierProvider.notifier)
                          .toggleMode(),
                      isVertical,
                      color: primary,
                    ),
                    SizedBox(width: isVertical ? 4 : 6),
                    if (selection.selectedPaths.isNotEmpty) ...[
                      _buildSelectionChip(context, selection, isVertical),
                      SizedBox(width: isVertical ? 2 : 4),
                    ],
                    _buildSelectAllButton(ref, selection, isVertical),
                  ],
                )
              : Row(
                  key: const ValueKey('normal'),
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _iconBtn(
                      Icons.undo,
                      tr('undo'),
                      canUndo ? notifier.undo : null,
                      isVertical,
                    ),
                    _iconBtn(
                      Icons.redo,
                      tr('redo'),
                      canRedo ? notifier.redo : null,
                      isVertical,
                    ),
                    _CompareHold(
                      builder: (start, end) => _iconBtn(
                        compareMode == CompareViewMode.split
                            ? Icons.vertical_split
                            : Icons.compare,
                        compareMode == CompareViewMode.split
                            ? tr('splitCompareExit')
                            : tr('compareHint'),
                        () => ref
                            .read(compareViewModeProvider.notifier)
                            .toggleSplit(),
                        isVertical,
                        onLongPressStart: (_) => start(),
                        onLongPressEnd: (_) => end(),
                        onLongPressCancel: end,
                        color: compareMode != CompareViewMode.off
                            ? primary
                            : null,
                      ),
                    ),
                    if (shots.isNotEmpty)
                      _buildFilterButton(
                        ref,
                        isVertical,
                        filterActive ? primary : onSurfaceVariant,
                      ),
                  ],
                ),
        ),
      if (hasImage && !isVertical)
        const VerticalDivider(width: 1, indent: 8, endIndent: 8),
      if (cameraState.isActive) ...[
        _iconBtn(
          Icons.photo_camera,
          tr(
            'cameraConnected',
            args: [cameraState.modelName ?? tr('cameraModelUnknown')],
          ),
          onStopTether,
          isVertical,
          color: cameraState.shutterFlash
              ? AppColors.success
              : AppColors.text,
        ),
        CameraShutterButton(size: _barBtnSize(isVertical), iconSize: _barIconSize(isVertical)),
      ],
    ];
  }

  Widget _buildFilterButton(WidgetRef ref, bool isVertical, Color color) {
    return SizedBox(
      width: _barBtnSize(isVertical),
      height: _barBtnSize(isVertical),
      child: PopupMenuButton<String>(
        icon: Icon(
          Icons.filter_alt,
          size: _barIconSize(isVertical),
          color: color,
        ),
        padding: EdgeInsets.zero,
        tooltip: tr('filter'),
        itemBuilder: (_) => [
          for (int r = 0; r <= 5; r++)
            CheckedPopupMenuItem(
              value: 'rating_$r',
              checked: ref.read(shotFilterProvider).minRating == r,
              child: Text(r == 0 ? tr('filterAllRatings') : '★ ≥ $r'),
            ),
          const PopupMenuDivider(),
          CheckedPopupMenuItem(
            value: 'flag_all',
            checked: ref.read(shotFilterProvider).flag == FlagFilter.all,
            child: Text(tr('filterAllFlags')),
          ),
          CheckedPopupMenuItem(
            value: 'flag_pick',
            checked: ref.read(shotFilterProvider).flag == FlagFilter.pickOnly,
            child: Text(tr('filterPickOnly')),
          ),
          CheckedPopupMenuItem(
            value: 'flag_hidereject',
            checked:
                ref.read(shotFilterProvider).flag == FlagFilter.rejectHidden,
            child: Text(tr('filterHideReject')),
          ),
        ],
        onSelected: (key) {
          final n = ref.read(shotFilterProvider.notifier);
          if (key.startsWith('rating_')) {
            n.setMinRating(int.parse(key.split('_')[1]));
          } else if (key == 'flag_all') {
            n.setFlag(FlagFilter.all);
          } else if (key == 'flag_pick') {
            n.setFlag(FlagFilter.pickOnly);
          } else if (key == 'flag_hidereject') {
            n.setFlag(FlagFilter.rejectHidden);
          }
        },
      ),
    );
  }

  Widget _iconBtn(
    IconData icon,
    String tooltip,
    VoidCallback? onPressed,
    bool isVertical, {
    VoidCallback? onLongPress,
    GestureLongPressStartCallback? onLongPressStart,
    GestureLongPressEndCallback? onLongPressEnd,
    VoidCallback? onLongPressCancel,
    Color? color,
    int badgeCount = 0,
    bool dot = false,
  }) {
    final box = _barBtnSize(isVertical);
    Widget iconWidget = Icon(
      icon,
      size: _barIconSize(isVertical),
      color: color,
    );

    // 角标
    if (badgeCount > 0) {
      iconWidget = Badge(
        label: Text('$badgeCount', style: AppTypography.caption),
        backgroundColor: AppColors.warning,
        child: iconWidget,
      );
    } else if (dot) {
      iconWidget = _dotted(iconWidget);
    }

    final btn = SizedBox(
      width: box,
      height: box,
      child: IconButton(
        icon: iconWidget,
        onPressed: onPressed,
        padding: EdgeInsets.zero,
        style: const ButtonStyle(
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        constraints: BoxConstraints(
          minWidth: box,
          minHeight: box,
          maxWidth: box,
          maxHeight: box,
        ),
      ),
    );

    if (onLongPress != null ||
        onLongPressStart != null ||
        onLongPressEnd != null) {
      return GestureDetector(
        onLongPress: onLongPress,
        onLongPressStart: onLongPressStart,
        onLongPressEnd: onLongPressEnd,
        onLongPressCancel: onLongPressCancel,
        child: Tooltip(
          message: tooltip,
          triggerMode: TooltipTriggerMode.manual,
          child: btn,
        ),
      );
    } else {
      return Tooltip(message: tooltip, child: btn);
    }
  }

  Widget _buildAdaptiveActions(
    List<_BarAction> actions,
    double maxWidth,
    bool isVertical,
    String? fileName,
  ) {
    final btnW = isVertical ? 34.0 : 48.0;
    const menuW = 44.0;

    final always = actions.where((a) => a.alwaysVisible).toList();
    final rest = actions.where((a) => !a.alwaysVisible).toList()
      ..sort((a, b) => b.priority.compareTo(a.priority));

    final budget = maxWidth - always.length * btnW - menuW;
    final canShow = rest.isEmpty
        ? 0
        : (budget / btnW).floor().clamp(0, rest.length);

    final shownRest = rest.take(canShow).toList();
    final overflow = rest.skip(canShow).toList();

    final shown = [...always, ...shownRest]
      ..sort((a, b) => b.priority.compareTo(a.priority));

    // 文件名只用按钮剩下的地方：有按钮收进了菜单，或者剩得太少，就不写
    const nameMargin = EdgeInsets.only(left: AppSpacing.lg, right: AppSpacing.sm);
    final free = maxWidth - shown.length * _barBtnSize(isVertical) - nameMargin.horizontal;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final a in shown)
          _iconBtn(
            a.icon,
            a.tooltip,
            a.onPressed,
            isVertical,
            onLongPress: a.onLongPress,
            color: a.color,
            badgeCount: a.badgeCount,
            dot: a.dot,
          ),
        if (overflow.isNotEmpty)
          SizedBox(
            width: _barBtnSize(isVertical),
            height: _barBtnSize(isVertical),
            child: PopupMenuButton<String>(
              icon: overflow.any((a) => a.dot)
                  ? _dotted(Icon(Icons.more_vert, size: _barIconSize(isVertical)))
                  : Icon(Icons.more_vert, size: _barIconSize(isVertical)),
              padding: EdgeInsets.zero,
              tooltip: '',
              itemBuilder: (_) => [
                for (final a in overflow)
                  PopupMenuItem(
                    value: a.menuKey,
                    enabled: a.onPressed != null,
                    child: Row(
                      children: [
                        a.dot
                            ? _dotted(Icon(a.icon, size: 18, color: a.color))
                            : Icon(a.icon, size: 18, color: a.color),
                        const SizedBox(width: 12),
                        Flexible(child: Text(a.menuLabel ?? a.tooltip)),
                      ],
                    ),
                  ),
              ],
              onSelected: (key) {
                final a = overflow.firstWhere((x) => x.menuKey == key);
                a.onPressed?.call();
              },
            ),
          )
        else if (fileName != null && free >= 96)
          Expanded(
            child: Padding(
              padding: nameMargin,
              child: Align(
                alignment: Alignment.centerRight,
                child: FileNameText(fileName, style: AppTypography.label.copyWith(color: AppColors.text2)),
              ),
            ),
          ),
      ],
    );
  }

  /// 右上角一个小点：里面有要看的
  Widget _dotted(Widget icon) => Badge(smallSize: 6, backgroundColor: AppColors.text, child: icon);

  double _barBtnSize(bool isVertical) => isVertical ? 30 : 40;
  double _barIconSize(bool isVertical) => isVertical ? 17 : 20;

  /// 多选模式左侧区
  Widget _buildSelectionChip(
    BuildContext context,
    ExportSelection selection,
    bool isVertical,
  ) {
    final h = _barBtnSize(isVertical);
    return Flexible(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: isVertical ? 100 : 140),
        child: Container(
          height: h,
          padding: EdgeInsets.symmetric(horizontal: isVertical ? 10 : 12),
          decoration: BoxDecoration(
            color: Theme.of(
              context,
            ).colorScheme.primary.withValues(alpha: 0.15),
            borderRadius: BorderRadius.circular(h / 2),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  tr(
                    'selectedShots',
                    args: ['${selection.selectedPaths.length}'],
                  ),
                  style: AppTypography.caption.copyWith(
                    fontWeight: FontWeight.w600,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// "全选 / 全不选"
  Widget _buildSelectAllButton(
    WidgetRef ref,
    ExportSelection selection,
    bool isVertical,
  ) {
    final visible = ref.watch(filteredShotsProvider);
    final isAll = visible.isNotEmpty && visible.every((s) => selection.selectedPaths.contains(s.path));
    final label = isAll ? tr('selectNone') : tr('selectAll');

    return _iconBtn(isAll ? Icons.deselect : Icons.select_all, label, () {
      final n = ref.read(exportSelectionNotifierProvider.notifier);
      isAll ? n.clearSelection() : n.selectAll(visible.map((s) => s.path));
    }, isVertical);
  }
}

class _BarAction {
  final IconData icon;
  final String tooltip;

  /// 收进菜单时的字；不给就用 [tooltip]
  final String? menuLabel;
  final VoidCallback? onPressed;
  final VoidCallback? onLongPress;
  final Color? color;
  final bool alwaysVisible;
  final int priority;
  final String menuKey;
  final int badgeCount;
  final bool dot;

  const _BarAction({
    required this.icon,
    required this.tooltip,
    required this.menuKey,
    this.menuLabel,
    this.onPressed,
    this.onLongPress,
    this.color,
    this.alwaysVisible = false,
    this.priority = 0,
    this.badgeCount = 0,
    this.dot = false,
  });
}

/// 长按看原图，松手、手势被取消都回到按之前。按着的时候按钮没有了（进全屏、换成多选那一排），松手不会再来，也收回
class _CompareHold extends ConsumerStatefulWidget {
  const _CompareHold({required this.builder});
  final Widget Function(VoidCallback start, VoidCallback end) builder;

  @override
  ConsumerState<_CompareHold> createState() => _CompareHoldState();
}

class _CompareHoldState extends ConsumerState<_CompareHold> {
  late final _mode = ref.read(compareViewModeProvider.notifier);
  bool _held = false;

  void _start() {
    _held = true;
    _mode.startHold();
  }

  /// 只点一下也会来取消
  void _end() {
    if (!_held) return;
    _held = false;
    _mode.endHold();
  }

  @override
  void dispose() {
    // 控件树锁着，不能改 provider：延后一拍
    if (_held) scheduleMicrotask(_mode.endHold);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(_start, _end);
}
