import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/theme/app_colors.dart';
import '../core/theme/app_typography.dart';
import '../core/keybindings/app_action.dart';
import '../core/keybindings/keybinding_service.dart';
import '../widgets/preview/brush_resize_region.dart' show brushDragSupported;

class KeybindingSettingsScreen extends ConsumerWidget {
  const KeybindingSettingsScreen({super.key});
  static const _groups = <String, List<AppAction>>{
    'keyGroupOps': [
      AppAction.toggleFullscreen,
      AppAction.compareHold,
      AppAction.enterCrop,
      AppAction.zoomToggle,
      AppAction.panHold,
      AppAction.toggleMaskOverlay,
    ],
    'keyGroupRating': [
      AppAction.rate0,
      AppAction.rate1,
      AppAction.rate2,
      AppAction.rate3,
      AppAction.rate4,
      AppAction.rate5,
    ],
    'keyGroupFlag': [AppAction.flagPick, AppAction.flagReject],
    'keyGroupNav': [AppAction.prevImage, AppAction.nextImage],
    'brush': [AppAction.brushSmaller, AppAction.brushLarger],
  };

  /// Notes below the group titles, on keys that cannot be changed.
  static Map<String, List<String>> get _hints => {
    'brush': ['keyBrushHint', if (brushDragSupported) 'keyBrushDragHint', 'keyStrokeSelectHint'],
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final st = ref.watch(keybindingServiceProvider);
    return Scaffold(
      backgroundColor: AppColors.surround,
      appBar: _buildAppBar(context, ref),
      body: _buildBody(context, ref, st),
    );
  }

  PreferredSizeWidget _buildAppBar(BuildContext context, WidgetRef ref) {
    final notifier = ref.read(keybindingServiceProvider.notifier);
    return AppBar(
      title: Text(tr('settingsKeybindings')),
      backgroundColor: AppColors.surround,
      elevation: 0,
      actions: [
        TextButton(
          onPressed: () async {
            final ok = await showDialog<bool>(
              context: context,
              builder: (_) => AlertDialog(
                backgroundColor: AppColors.raised,
                title: Text(tr('keyResetTitle')),
                content: Text(tr('keyResetBody')),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context, false),
                    child: Text(tr('cancel')),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: Text(tr('reset')),
                  ),
                ],
              ),
            );
            if (ok == true) await notifier.resetDefaults();
          },
          child: Text(tr('reset')),
        ),
      ],
    );
  }

  Widget _buildBody(BuildContext context, WidgetRef ref, dynamic st) {
    // In wide windows at most 720 wide and centered, like the settings.
    return LayoutBuilder(
      builder: (context, c) => ListView(
      padding: EdgeInsets.symmetric(horizontal: c.maxWidth > 720 ? (c.maxWidth - 720) / 2 : 0),
      children: [
        for (final entry in _groups.entries) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 18, 16, 6),
            child: Text(
              tr(entry.key),
              style: AppTypography.title.copyWith(color: AppColors.text),
            ),
          ),
          for (final hint in _hints[entry.key] ?? const <String>[])
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
              child: Text(tr(hint), style: AppTypography.label.copyWith(color: AppColors.text3)),
            ),
          for (final action in entry.value)
            ListTile(
              dense: true,
              title: Text(
                tr(action.labelKey),
                style: AppTypography.body,
              ),
              trailing: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: st.keyFor(action) == null
                      ? Colors.transparent
                      : AppColors.hairline,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color: st.keyFor(action) == null
                        ? AppColors.text3
                        : AppColors.outline,
                  ),
                ),
                child: Text(
                  keyDisplayName(st.keyFor(action)),
                  style: AppTypography.label.copyWith(
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: st.keyFor(action) == null
                        ? AppColors.text3
                        : AppColors.text,
                  ),
                ),
              ),
              onTap: () => _recordBinding(context, ref, action),
            ),
        ],
        const SizedBox(height: 20),
      ],
      ),
    );
  }

  Future<void> _recordBinding(
    BuildContext context,
    WidgetRef ref,
    AppAction action,
  ) async {
    final notifier = ref.read(keybindingServiceProvider.notifier);
    final result = await showDialog(
      context: context,
      builder: (_) => _KeyRecordDialog(action: action),
    );
    if (!context.mounted) return;
    if (result == null) return; // Cancelled
    if (result == 'CLEAR') {
      await notifier.clearBinding(action);
      return;
    }
    final key = result as LogicalKeyboardKey;
    final conflict = notifier.conflictFor(key, action);
    if (conflict != null) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          backgroundColor: AppColors.raised,
          title: Text(tr('keyConflictTitle')),
          content: Text(
            tr(
              'keyConflictBody',
              args: [keyDisplayName(key), tr(conflict.labelKey)],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(tr('cancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(tr('keyConflictOverride')),
            ),
          ],
        ),
      );
      if (!context.mounted) return;
      if (ok != true) return;
    }
    await notifier.setBinding(action, key);
  }
}

class _KeyRecordDialog extends StatefulWidget {
  final AppAction action;
  const _KeyRecordDialog({required this.action});
  @override
  State<_KeyRecordDialog> createState() => _KeyRecordDialogState();
}

class _KeyRecordDialogState extends State<_KeyRecordDialog> {
  String? _error;

  /// Keys that cannot be bound to normal actions.
  static final _forbiddenNonHold = {
    LogicalKeyboardKey.escape,
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.numpadEnter,
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.controlRight,
    LogicalKeyboardKey.shiftLeft,
    LogicalKeyboardKey.shiftRight,
    LogicalKeyboardKey.altLeft,
    LogicalKeyboardKey.altRight,
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.metaRight,
  };

  /// For held actions only Esc and Enter are ruled out.
  static final _forbiddenHold = {
    LogicalKeyboardKey.escape,
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.numpadEnter,
  };

  bool get _isHold => widget.action.isHold;

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.handled;
    final key = event.logicalKey;

    final forbidden = _isHold ? _forbiddenHold : _forbiddenNonHold;
    if (forbidden.contains(key)) {
      setState(() => _error = tr('keyForbidden'));
      return KeyEventResult.handled;
    }
    if (!_isHold &&
        (HardwareKeyboard.instance.isControlPressed ||
            HardwareKeyboard.instance.isAltPressed ||
            HardwareKeyboard.instance.isMetaPressed ||
            HardwareKeyboard.instance.isShiftPressed)) {
      setState(() => _error = tr('keyForbidden'));
      return KeyEventResult.handled;
    }

    Navigator.pop(context, key);
    return KeyEventResult.handled;
  }

  Widget _buildContent() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          tr('keyPressPrompt'),
          style: AppTypography.label.copyWith(color: AppColors.text2),
        ),
        const SizedBox(height: 12),
        const Icon(Icons.keyboard, size: 40, color: AppColors.text3),
        if (_error != null) ...[
          const SizedBox(height: 10),
          Text(
            _error!,
            style: AppTypography.label.copyWith(
              color: AppColors.warning,
            ),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: AppColors.raised,
      title: Text(tr(widget.action.labelKey)),
      content: Focus(
        autofocus: true,
        onKeyEvent: _onKey,
        child: _buildContent(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, 'CLEAR'),
          child: Text(tr('keyClear')),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, null),
          child: Text(tr('cancel')),
        ),
      ],
    );
  }
}
