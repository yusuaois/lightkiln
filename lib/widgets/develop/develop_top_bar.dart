import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../../core/keybindings/app_action.dart';
import '../../core/theme/app_colors.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import '../../screens/settings_screen.dart';
import '../../state/providers.dart';
import '../app/file_name_text.dart';
import '../app/window_frame.dart';
import '../export/export_queue_panel.dart';
import '../tether/camera_shutter_button.dart';

/// Top bar of the landscape layout, with the file name in the free space on the right. In a
/// [TitleBar] that space also drags the window. Portrait uses [PortraitTopBar].
class DevelopTopBar extends ConsumerWidget {
  final VoidCallback onExport;
  final VoidCallback onSync;
  final VoidCallback? onHdrMerge;
  final VoidCallback onTetherFolder;
  final VoidCallback onTetherCamera;
  final VoidCallback onStopTether;
  final VoidCallback onAI;
  final VoidCallback onAILongPress;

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
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final _ = ref.listen(historyPanelProvider, (_, _) {});
    final path = ref.watch(activeFilePathProvider);
    final image = ref.watch(imageNotifierProvider).value;
    final shaders = ref.watch(shaderRegistryProvider).value;

    final hasImage = image != null && shaders != null;
    final inTitleBar = TitleBar.isInPage(context);
    final isVertical = !inTitleBar && MediaQuery.of(context).size.shortestSide < 600;
    final primary = Theme.of(context).colorScheme.primary;
    final onSurfaceVariant = Theme.of(context).colorScheme.onSurfaceVariant;

    final actions = _buildToolActions(context, ref, hasImage, primary);

    // A layer of its own, so that repaints of the preview do not repaint the bar.
    return RepaintBoundary(
      child: Container(
        padding: inTitleBar
            ? EdgeInsets.zero
            : EdgeInsets.symmetric(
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
                  inTitleBar,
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
          tooltip: withKeyOf(ref, AppAction.enterCrop, tr('crop')),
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
        ),
      if (ref.watch(exportQueueProvider.select((jobs) => jobs.isNotEmpty)))
        _BarAction(
          icon: Icons.pending_actions_rounded,
          tooltip: tr('exportQueueTitle'),
          menuKey: 'exportqueue',
          onPressed: () => showExportQueue(context),
          priority: 98,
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
          tooltip: withKeyOf(ref, AppAction.toggleFullscreen, tr('fullscreenPreview')),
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
      if (cameraTetheringSupported && !cameraState.isActive && session == null)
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
        // Without a photo the home page shows the notice itself.
        dot: hasImage && ref.watch(updateDotProvider),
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
                    _buildSelectAllButton(ref, isVertical),
                  ],
                )
              : Row(
                  key: const ValueKey('normal'),
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _iconBtn(
                      Icons.undo,
                      undoTooltip(),
                      canUndo ? notifier.undo : null,
                      isVertical,
                    ),
                    _iconBtn(
                      Icons.redo,
                      undoTooltip(redo: true),
                      canRedo ? notifier.redo : null,
                      isVertical,
                    ),
                    CompareHold(
                      builder: (start, end) => _iconBtn(
                        compareMode == CompareViewMode.split
                            ? Icons.vertical_split
                            : Icons.compare,
                        compareTooltip(ref, isSplit: compareMode == CompareViewMode.split),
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
        VerticalDivider(
          width: 1,
          indent: TitleBar.isInPage(context) ? 12 : 8,
          endIndent: TitleBar.isInPage(context) ? 12 : 8,
        ),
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
      child: PopupMenuButton<VoidCallback>(
        icon: Icon(
          Icons.filter_alt,
          size: _barIconSize(isVertical),
          color: color,
        ),
        padding: EdgeInsets.zero,
        tooltip: tr('filter'),
        itemBuilder: (_) => shotFilterItems(ref),
        onSelected: (choose) => choose(),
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
    bool inTitleBar,
    String? fileName,
  ) {
    final btnW = isVertical ? 34.0 : 48.0;
    const menuW = 44.0;
    // Some room is always left to drag the window.
    const dragW = 48.0;

    final always = actions.where((a) => a.alwaysVisible).toList();
    final rest = actions.where((a) => !a.alwaysVisible).toList()
      ..sort((a, b) => b.priority.compareTo(a.priority));

    final budget = maxWidth - always.length * btnW - menuW - (inTitleBar ? dragW : 0);
    final canShow = rest.isEmpty
        ? 0
        : (budget / btnW).floor().clamp(0, rest.length);

    final shownRest = rest.take(canShow).toList();
    final overflow = rest.skip(canShow).toList();

    final shown = [...always, ...shownRest]
      ..sort((a, b) => b.priority.compareTo(a.priority));

    // The file name only gets what the buttons leave. None when buttons moved to the menu or too
    // little is left.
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
                        Flexible(child: Text(a.tooltip)),
                      ],
                    ),
                  ),
              ],
              onSelected: (key) {
                final a = overflow.firstWhere((x) => x.menuKey == key);
                a.onPressed?.call();
              },
            ),
          ),
        if (inTitleBar)
          Expanded(
            child: WindowDragArea(
              child: overflow.isNotEmpty || free < 96
                  ? const SizedBox.expand()
                  : fileName == null
                  ? const WindowTitle('Lightkiln', color: AppColors.text2)
                  : WindowTitle(fileName, color: AppColors.text),
            ),
          )
        else if (overflow.isEmpty && fileName != null && free >= 96)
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

  /// Adds a dot in the top right corner: something inside needs attention.
  Widget _dotted(Widget icon) => Badge(smallSize: 6, backgroundColor: AppColors.text, child: icon);

  double _barBtnSize(bool isVertical) => isVertical ? 30 : 40;
  double _barIconSize(bool isVertical) => isVertical ? 17 : 20;

  /// Left part in multi-select mode.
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

  /// "Select all" / "Deselect all".
  Widget _buildSelectAllButton(WidgetRef ref, bool isVertical) {
    final (:icon, :label, :onPressed) = selectAllAction(ref);
    return _iconBtn(icon, label, onPressed, isVertical);
  }
}

/// Items of the filter menu. The value of each is its action.
List<PopupMenuEntry<VoidCallback>> shotFilterItems(WidgetRef ref) {
  final filter = ref.read(shotFilterProvider);
  final notifier = ref.read(shotFilterProvider.notifier);
  return [
    for (int r = 0; r <= 5; r++)
      CheckedPopupMenuItem(
        value: () => notifier.setMinRating(r),
        checked: filter.minRating == r,
        child: Text(r == 0 ? tr('filterAllRatings') : '★ ≥ $r'),
      ),
    const PopupMenuDivider(),
    for (final (flag, label) in [
      (FlagFilter.all, tr('filterAllFlags')),
      (FlagFilter.pickOnly, tr('filterPickOnly')),
      (FlagFilter.rejectHidden, tr('filterHideReject')),
    ])
      CheckedPopupMenuItem(
        value: () => notifier.setFlag(flag),
        checked: filter.flag == flag,
        child: Text(label),
      ),
  ];
}

/// "Select all" in multi-select mode, or "Deselect all" when everything shown is selected.
({IconData icon, String label, VoidCallback onPressed}) selectAllAction(WidgetRef ref) {
  final selected = ref.watch(exportSelectionNotifierProvider).selectedPaths;
  final visible = ref.watch(filteredShotsProvider);
  final notifier = ref.read(exportSelectionNotifierProvider.notifier);
  return visible.isNotEmpty && visible.every((s) => selected.contains(s.path))
      ? (icon: Icons.deselect, label: tr('selectNone'), onPressed: notifier.clearSelection)
      : (icon: Icons.select_all, label: tr('selectAll'), onPressed: () => notifier.selectAll(visible.map((s) => s.path)));
}

class _BarAction {
  final IconData icon;
  final String tooltip;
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
    this.onPressed,
    this.onLongPress,
    this.color,
    this.alwaysVisible = false,
    this.priority = 0,
    this.badgeCount = 0,
    this.dot = false,
  });
}

/// Tooltip of undo and redo.
String undoTooltip({bool redo = false}) => withShortcut(
  tr(redo ? 'redo' : 'undo'),
  defaultTargetPlatform == TargetPlatform.macOS
      ? (redo ? '⇧⌘Z' : '⌘Z')
      : (redo ? 'Ctrl+Shift+Z' : 'Ctrl+Z'),
);

/// Tooltip of the button to compare with the original.
String compareTooltip(WidgetRef ref, {required bool isSplit}) => isSplit
    ? tr('splitCompareExit')
    : '${withKeyOf(ref, AppAction.compareHold, tr('compareHint'))} · ${tr('compareSplitHint')}';

/// Shows the original while pressed. A release or cancelled gesture goes back to before, and so
/// does unmounting (entering fullscreen, multi-select), after which no release comes.
class CompareHold extends ConsumerStatefulWidget {
  const CompareHold({super.key, required this.builder});
  final Widget Function(VoidCallback start, VoidCallback end) builder;

  @override
  ConsumerState<CompareHold> createState() => _CompareHoldState();
}

class _CompareHoldState extends ConsumerState<CompareHold> {
  late final _mode = ref.read(compareViewModeProvider.notifier);
  bool _held = false;

  void _start() {
    _held = true;
    _mode.startHold();
  }

  /// A tap ends with a cancel too.
  void _end() {
    if (!_held) return;
    _held = false;
    _mode.endHold();
  }

  @override
  void dispose() {
    // The widget tree is locked and providers cannot change: use a microtask.
    if (_held) scheduleMicrotask(_mode.endHold);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(_start, _end);
}
