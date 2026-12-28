import 'dart:math' as math;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/keybindings/app_action.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import '../../screens/settings_screen.dart';
import '../../state/providers.dart';
import '../export/export_queue_panel.dart';
import 'develop_top_bar.dart';

/// Bar above the preview in portrait: going back and the original on the left, next steps on the
/// right, the rest in the menu at the right end.
///
/// Every button keeps its place at any width, with or without a tether. Those that do not apply are
/// grayed out.
class PortraitTopBar extends StatelessWidget {
  const PortraitTopBar({
    super.key,
    required this.onExport,
    required this.onSync,
    required this.onHdrMerge,
    required this.onTetherFolder,
    required this.onTetherCamera,
    required this.onAI,
    this.onMultiSelect,
  });

  final VoidCallback onExport, onSync, onHdrMerge, onTetherFolder, onTetherCamera, onAI;

  /// Enters multi-select. Set when the filmstrip is not shown, whose filter and multi-select
  /// buttons ([ThumbStripActions]) then move to the menu.
  final VoidCallback? onMultiSelect;

  /// Height and maximum width of a cell. The visible card is lower, and cells extend above and
  /// below it by [overhang].
  static const _cell = AppSpacing.hitTouch;
  static const overhang = (_cell - _buttonSize) / 2;

  @override
  Widget build(BuildContext context) {
    // A layer of its own, so that repaints of the preview do not repaint the bar.
    return RepaintBoundary(
      child: SizedBox(
        height: _cell,
        child: Stack(
          children: [
            const Positioned.fill(
              top: overhang,
              bottom: overhang,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: AppColors.surface,
                  borderRadius: BorderRadius.all(Radius.circular(AppRadii.card)),
                ),
              ),
            ),
            LayoutBuilder(
              builder: (_, box) => Consumer(
                builder: (context, ref, _) {
                  final hasImage =
                      ref.watch(imageNotifierProvider.select((s) => s.value != null)) &&
                      ref.watch(shaderRegistryProvider.select((s) => s.value != null));
                  final isCropping = ref.watch(cropEditModeProvider);
                  final selection = ref.watch(exportSelectionNotifierProvider);
                  final (left, middle, right) = !hasImage
                      ? _start(context, ref)
                      : selection.multiSelectMode && !isCropping
                      ? _selecting(context, ref, selection.selectedPaths.length)
                      : _editing(context, ref, isCropping);
                  // Full width when six cells fit, otherwise all get narrower.
                  final width = math.min(_cell, box.maxWidth / 6);
                  Widget cell(Widget button) => SizedBox(
                    width: width,
                    child: Center(child: button),
                  );
                  return Row(
                    children: [
                      ...left.map(cell),
                      Expanded(child: middle),
                      ...right.map(cell),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  _Buttons _editing(BuildContext context, WidgetRef ref, bool isCropping) {
    final canUndo = ref.watch(documentProvider.select((s) => s.canUndo));
    final canRedo = ref.watch(documentProvider.select((s) => s.canRedo));
    final document = ref.read(documentProvider.notifier);
    final compare = ref.watch(compareViewModeProvider);
    final isSplit = compare == CompareViewMode.split;
    VoidCallback? unlessCropping(VoidCallback action) => isCropping ? null : action;
    return (
      [
        _button(context, Icons.undo, undoTooltip(), canUndo ? unlessCropping(document.undo) : null),
        _button(context, Icons.redo, undoTooltip(redo: true), canRedo ? unlessCropping(document.redo) : null),
        CompareHold(
          builder: (start, end) => GestureDetector(
            onLongPressStart: isCropping ? null : (_) => start(),
            onLongPressEnd: (_) => end(),
            onLongPressCancel: end,
            child: _button(
              context,
              isSplit ? Icons.vertical_split : Icons.compare,
              compareTooltip(ref, isSplit: isSplit),
              unlessCropping(ref.read(compareViewModeProvider.notifier).toggleSplit),
              active: compare != CompareViewMode.off,
              hasLongPress: true,
            ),
          ),
        ),
      ],
      const SizedBox(),
      [
        _button(context, Icons.crop, withKeyOf(ref, AppAction.enterCrop, tr('crop')), () {
          if (!isCropping) enterCropMode(ref);
        }, active: isCropping),
        GestureDetector(
          onLongPress: () => showExportQueue(context),
          child: _button(
            context,
            Icons.ios_share_rounded,
            tr('export'),
            unlessCropping(onExport),
            badge: ref.watch(exportQueuePendingCountProvider),
            hasLongPress: true,
          ),
        ),
        _more(context, ref),
      ],
    );
  }

  _Buttons _selecting(BuildContext context, WidgetRef ref, int count) {
    final all = selectAllAction(ref);
    return (
      [
        _button(
          context,
          Icons.close,
          tr('multiSelectExit'),
          ref.read(exportSelectionNotifierProvider.notifier).toggleMode,
        ),
      ],
      Align(
        alignment: Alignment.centerLeft,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(tr('selectedShots', args: ['$count']), style: AppTypography.body),
        ),
      ),
      [
        _button(context, all.icon, all.label, all.onPressed),
        _button(context, Icons.hdr_on, tr('hdrMerge'), count >= 2 ? onHdrMerge : null),
        _button(context, Icons.sync, tr('syncAdjustments'), count >= 1 ? onSync : null),
        _button(context, Icons.ios_share_rounded, tr('export'), count >= 1 ? onExport : null),
      ],
    );
  }

  _Buttons _start(BuildContext context, WidgetRef ref) => (
    [
      if (ref.watch(tetherSessionNotifierProvider) == null) ...[
        if (cameraTetheringSupported)
          _button(context, Icons.photo_camera_outlined, tr('tetherCamera'), onTetherCamera),
        _button(context, Icons.cable_rounded, tr('tetherFolderMonitor'), onTetherFolder),
      ],
    ],
    const SizedBox(),
    [_button(context, Icons.settings_outlined, tr('settings'), () => _openSettings(context))],
  );

  Widget _more(BuildContext context, WidgetRef ref) {
    final hasUpdate = ref.watch(updateDotProvider);
    Widget dotted(Widget icon) =>
        Badge(isLabelVisible: hasUpdate, smallSize: 6, backgroundColor: AppColors.text, child: icon);
    return PopupMenuButton<VoidCallback>(
      icon: dotted(const Icon(Icons.more_vert)),
      style: _style(context),
      onSelected: (action) => action(),
      itemBuilder: (button) {
        final isFiltering = ref.read(shotFilterProvider).isActive;
        final pending = ref.read(exportQueuePendingCountProvider);
        return [
          if (onMultiSelect case final multiSelect?) ...[
            _row(
              Icon(_filterIcon(isFiltering), color: isFiltering ? Theme.of(context).colorScheme.primary : null),
              tr('filter'),
              () => _showFilter(button, ref),
            ),
            _row(const Icon(Icons.checklist_rounded), tr('multiSelect'), multiSelect),
            const PopupMenuDivider(),
          ],
          _row(
            const Icon(Icons.fullscreen),
            tr('fullscreenPreview'),
            () => ref.read(fullscreenPreviewProvider.notifier).set(true),
          ),
          _row(const Icon(Icons.auto_awesome_outlined), tr('aiColorSuggestion'), onAI),
          _row(
            Icon(
              Icons.colorize,
              color: ref.read(colorPickerModeProvider) ? Theme.of(context).colorScheme.primary : null,
            ),
            tr('colorPicker'),
            ref.read(colorPickerModeProvider.notifier).toggle,
            enabled: !ref.read(cropEditModeProvider),
          ),
          const PopupMenuDivider(),
          if (ref.read(tetherSessionNotifierProvider) == null) ...[
            if (cameraTetheringSupported)
              _row(const Icon(Icons.photo_camera_outlined), tr('tetherCamera'), onTetherCamera),
            _row(const Icon(Icons.cable_rounded), tr('tetherFolderMonitor'), onTetherFolder),
            const PopupMenuDivider(),
          ],
          if (ref.read(exportQueueProvider).isNotEmpty)
            _row(
              const Icon(Icons.ios_share_rounded),
              tr('exportQueueTitle'),
              () => showExportQueue(context),
              trailing: pending > 0 ? Text('$pending') : null,
            ),
          _row(dotted(const Icon(Icons.settings_outlined)), tr('settings'), () => _openSettings(context)),
        ];
      },
    );
  }

  PopupMenuItem<VoidCallback> _row(
    Widget icon,
    String label,
    VoidCallback action, {
    bool enabled = true,
    Widget? trailing,
  }) => PopupMenuItem(
    value: action,
    enabled: enabled,
    // Large text wraps an item into two lines: keep items apart.
    padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md, vertical: AppSpacing.sm),
    child: Row(
      children: [
        IconTheme.merge(
          data: const IconThemeData(size: 20, color: AppColors.text2),
          child: icon,
        ),
        const SizedBox(width: AppSpacing.md),
        Expanded(child: Text(label)),
        ?trailing,
      ],
    ),
  );

  /// Opens the filter menu at [button].
  Future<void> _showFilter(BuildContext button, WidgetRef ref) async {
    final box = button.findRenderObject()! as RenderBox;
    final overlay = Navigator.of(button).overlay!.context.findRenderObject()! as RenderBox;
    final choose = await showMenu(
      context: button,
      position: RelativeRect.fromRect(
        box.localToGlobal(Offset.zero, ancestor: overlay) & box.size,
        Offset.zero & overlay.size,
      ),
      items: shotFilterItems(ref),
    );
    choose?.call();
  }

  void _openSettings(BuildContext context) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const SettingsScreen()));
}

/// Left, center, right.
typedef _Buttons = (List<Widget>, Widget, List<Widget>);

/// Filter and multi-select at the right end of the filmstrip.
class ThumbStripActions extends ConsumerWidget {
  const ThumbStripActions({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isFiltering = ref.watch(shotFilterProvider.select((f) => f.isActive));
    final isSelecting = ref.watch(exportSelectionNotifierProvider.select((s) => s.multiSelectMode));
    return SizedBox(
      width: AppSpacing.hitTouch,
      child: Column(
        children: [
          Expanded(
            child: Center(
              child: PopupMenuButton<VoidCallback>(
                icon: Icon(_filterIcon(isFiltering)),
                tooltip: tr('filter'),
                style: _style(context, color: AppColors.text2, active: isFiltering),
                onSelected: (choose) => choose(),
                itemBuilder: (_) => shotFilterItems(ref),
              ),
            ),
          ),
          Expanded(
            child: Center(
              child: _button(
                context,
                Icons.checklist_rounded,
                tr(isSelecting ? 'multiSelectExit' : 'multiSelect'),
                ref.read(exportSelectionNotifierProvider.notifier).toggleMode,
                color: AppColors.text2,
                active: isSelecting,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

IconData _filterIcon(bool isFiltering) => isFiltering ? Icons.filter_alt : Icons.filter_alt_outlined;

/// Diameter of the visible circle, also the height of the card.
const _buttonSize = 36.0;

ButtonStyle _style(BuildContext context, {Color color = AppColors.text, bool active = false}) => IconButton.styleFrom(
  foregroundColor: active ? Theme.of(context).colorScheme.primary : color,
  disabledForegroundColor: AppColors.textOff,
  iconSize: 20,
  padding: EdgeInsets.zero,
  minimumSize: const Size.square(_buttonSize),
  // Extend the tap target to the whole cell, also on platforms with a mouse.
  tapTargetSize: MaterialTapTargetSize.padded,
);

/// With [hasLongPress] a long press does something else, so the tooltip must not appear.
Widget _button(
  BuildContext context,
  IconData icon,
  String label,
  VoidCallback? onPressed, {
  Color color = AppColors.text,
  bool active = false,
  int badge = 0,
  bool hasLongPress = false,
}) => Tooltip(
  message: label,
  triggerMode: hasLongPress ? TooltipTriggerMode.manual : null,
  child: IconButton(
    icon: Badge(
      isLabelVisible: badge > 0,
      label: Text('$badge', style: AppTypography.caption),
      backgroundColor: AppColors.warning,
      child: Icon(icon),
    ),
    isSelected: active ? true : null,
    style: _style(context, color: color, active: active),
    onPressed: onPressed,
  ),
);
