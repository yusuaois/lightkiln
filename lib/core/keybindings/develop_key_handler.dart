import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_action.dart';
import '../models/tethered_shot.dart';
import '../../state/providers.dart';

/// Whether the focus is in a text field that accepts input. Read-only fields do not count.
bool isTypingText() {
  final field = FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<EditableText>();
  return field != null && !field.readOnly;
}

/// Ends all held actions. Call it when the key-up event may never arrive: the app loses focus, or
/// the focus moves to another page.
void releaseHeldActions(WidgetRef ref) {
  if (ref.read(compareBypassProvider)) ref.read(compareBypassProvider.notifier).set(false);
  if (ref.read(previewPanHoldProvider)) ref.read(previewPanHoldProvider.notifier).set(false);
  ref.read(compareViewModeProvider.notifier).endHold();
}

/// Ends the held action bound to [key], if there is one.
///
/// Runs before any other condition: a release counts in text fields, fullscreen and crop editing
/// too.
bool _releaseHeld(WidgetRef ref, LogicalKeyboardKey key, KeybindingState keys) {
  switch (keys.actionFor(key)) {
    case AppAction.compareHold when ref.read(compareBypassProvider):
      ref.read(compareBypassProvider.notifier).set(false);
      return true;
    case AppAction.panHold when ref.read(previewPanHoldProvider):
      ref.read(previewPanHoldProvider.notifier).set(false);
      return true;
    default:
      return false;
  }
}

/// Actions that also work in fullscreen.
const _fullscreenActions = {
  AppAction.toggleFullscreen,
  AppAction.zoomToggle,
  AppAction.panHold,
  AppAction.brushSmaller,
  AppAction.brushLarger,
};

/// Handles a key event in the fullscreen preview.
///
/// Accepts Esc, undo, redo, the zoom keys, [_fullscreenActions] and the release of held keys.
KeyEventResult handleFullscreenKeyEvent(WidgetRef ref, KeyEvent event, KeybindingState keys) {
  if (event is KeyUpEvent && _releaseHeld(ref, event.logicalKey, keys)) return KeyEventResult.handled;
  if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) {
    ref.read(fullscreenPreviewProvider.notifier).set(false);
    return KeyEventResult.handled;
  }
  if (_handleUndoKey(ref, event)) return KeyEventResult.handled;
  final zoom = _handleZoomKey(ref, event);
  if (zoom != null) return zoom;
  final action = _actionOf(event, keys);
  if (action == null || !_fullscreenActions.contains(action)) return KeyEventResult.ignored;
  return _handleAction(ref, action, event, ref.read(cropEditModeProvider));
}

bool get _ctrlPressed => HardwareKeyboard.instance.isControlPressed || HardwareKeyboard.instance.isMetaPressed;

const _brushActions = {AppAction.brushSmaller, AppAction.brushLarger};

/// The action of a key event: the one bound to the key, or to the character typed with AltGr.
///
/// Null when there is none or a modifier rules it out.
AppAction? _actionOf(KeyEvent event, KeybindingState keys) {
  final typed = _typedWithAltGr(event, keys);
  final action = typed ?? keys.actionFor(event.logicalKey);
  // Held actions allow modifiers, others do not. Shift on the two brush actions changes the
  // hardness.
  if (action == null || action.isHold) return action;
  if (typed == null && (_ctrlPressed || HardwareKeyboard.instance.isAltPressed)) return null;
  return HardwareKeyboard.instance.isShiftPressed && !_brushActions.contains(action) ? null : action;
}

/// The action whose key has the character typed with AltGr (Ctrl + Alt, or the right Alt).
///
/// Some keyboards type brackets that way, with a digit as the logical key. A character that is the
/// key's own does not count: Ctrl + Alt + 0 is not a rating.
AppAction? _typedWithAltGr(KeyEvent event, KeybindingState keys) {
  final keyboard = HardwareKeyboard.instance, typed = event.character;
  if (typed == null || typed.isEmpty || !keyboard.isAltPressed) return null;
  if (!keyboard.isControlPressed && !keyboard.isLogicalKeyPressed(LogicalKeyboardKey.altRight)) return null;
  for (final MapEntry(key: action, value: key) in keys.bindings.entries) {
    if (key == null || key == event.logicalKey || action.isHold) continue;
    final printable = key.keyId & LogicalKeyboardKey.planeMask == LogicalKeyboardKey.unicodePlane;
    if (printable && String.fromCharCode(key.keyId) == typed) return action;
  }
  return null;
}

/// Changes the brush size, or with Shift the hardness. Key repeats continue the change.
KeyEventResult _changeBrush(WidgetRef ref, KeyEvent event, {required bool more}) {
  if (event is KeyUpEvent) return KeyEventResult.ignored;
  final brush = ref.read(activeBrushProvider).current;
  if (brush == null) return KeyEventResult.ignored;
  // During a stroke or a slider drag, change nothing but do not pass the key on either.
  if (ref.read(renderSchedulerProvider).interacting) return KeyEventResult.handled;
  final hud = ref.read(brushHudProvider.notifier);
  if (HardwareKeyboard.instance.isShiftPressed) {
    brush.setHardness(steppedBrushHardness(brush.hardness, harder: more));
    hud.hardness();
  } else {
    brush.setRadius(steppedBrushRadius(brush.radius, larger: more, min: brush.radiusMin, max: brush.radiusMax));
    hud.size();
  }
  return KeyEventResult.handled;
}

/// Keys that zoom with Ctrl or ⌘. Plus is its own key on some keyboards and needs Shift on others.
final _zoomKeys = {
  LogicalKeyboardKey.digit0: PreviewZoomCommand.fit,
  LogicalKeyboardKey.numpad0: PreviewZoomCommand.fit,
  LogicalKeyboardKey.digit1: PreviewZoomCommand.oneToOne,
  LogicalKeyboardKey.numpad1: PreviewZoomCommand.oneToOne,
  LogicalKeyboardKey.equal: PreviewZoomCommand.zoomIn,
  LogicalKeyboardKey.add: PreviewZoomCommand.zoomIn,
  LogicalKeyboardKey.numpadAdd: PreviewZoomCommand.zoomIn,
  LogicalKeyboardKey.minus: PreviewZoomCommand.zoomOut,
  LogicalKeyboardKey.numpadSubtract: PreviewZoomCommand.zoomOut,
};

/// Handles the zoom shortcuts. Returns null for other keys.
KeyEventResult? _handleZoomKey(WidgetRef ref, KeyEvent event) {
  final command = _zoomKeys[event.logicalKey];
  // Not with Alt: AltGr is Ctrl + Alt on some keyboards and types other characters.
  if (command == null || !_ctrlPressed || HardwareKeyboard.instance.isAltPressed || event is KeyUpEvent) return null;
  return _zoom(ref, event, command);
}

/// Handles Ctrl + Z and Ctrl + Shift + Z. Returns false for other keys.
///
/// During a stroke, a slider drag or a crop the key is handled but does nothing.
bool _handleUndoKey(WidgetRef ref, KeyEvent event) {
  if (event is! KeyDownEvent || !_ctrlPressed || event.logicalKey != LogicalKeyboardKey.keyZ) return false;
  if (ref.read(renderSchedulerProvider).interacting || ref.read(cropEditModeProvider)) return true;
  final doc = ref.read(documentProvider.notifier);
  HardwareKeyboard.instance.isShiftPressed ? doc.redo() : doc.undo();
  return true;
}

final _deleteKeys = {LogicalKeyboardKey.delete, LogicalKeyboardKey.backspace};

/// The key whose last press deleted a stroke. Its repeats and release count as handled.
LogicalKeyboardKey? _deleteHeld;

/// Handles Delete and Backspace, which delete the selected stroke, before actions bound to them.
///
/// Returns false for other keys. During a stroke or a slider drag the key is handled but does
/// nothing. After the deletion nothing is selected, so repeats and the release also count as
/// handled.
bool _handleDeleteKey(WidgetRef ref, KeyEvent event) {
  if (event is! KeyDownEvent) return event.logicalKey == _deleteHeld;
  if (!_deleteKeys.contains(event.logicalKey)) return false;
  final stroke = ref.read(strokeSelectionProvider).stroke;
  _deleteHeld = stroke == null ? null : event.logicalKey;
  if (stroke == null) return false;
  if (!ref.read(renderSchedulerProvider).interacting) {
    LocalAdjustmentActions(ref).deleteStroke(stroke.local, stroke.component, stroke.id);
  }
  return true;
}

/// Zooms on key down. Repeats are handled but do nothing.
KeyEventResult _zoom(WidgetRef ref, KeyEvent event, PreviewZoomCommand command) {
  final target = ref.read(previewZoomTargetProvider);
  final done = event is KeyDownEvent ? target.run(command) : event is KeyRepeatEvent && target.isAvailable;
  return done ? KeyEventResult.handled : KeyEventResult.ignored;
}

/// Handles a key event of the develop page:
/// ```dart
/// Focus(onKeyEvent: (_, e) => handleDevelopKeyEvent(ref, e, keys))
/// ```
KeyEventResult handleDevelopKeyEvent(
  WidgetRef ref,
  KeyEvent event,
  KeybindingState keys,
) {
  if (event is KeyUpEvent && _releaseHeld(ref, event.logicalKey, keys)) return KeyEventResult.handled;

  // Every key belongs to the text field while typing; Ctrl + Z there undoes the typing.
  if (isTypingText()) return KeyEventResult.ignored;

  if (_handleUndoKey(ref, event)) return KeyEventResult.handled;

  final zoom = _handleZoomKey(ref, event);
  if (zoom != null) return zoom;

  final inCrop = ref.read(cropEditModeProvider);

  // Esc/Enter in crop mode
  if (inCrop && event is KeyDownEvent) {
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      cancelCrop(ref);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter) {
      commitCrop(ref);
      return KeyEventResult.handled;
    }
  }

  // Esc ends sampling on the photo, or else deselects the stroke being changed.
  if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) {
    if (ref.read(componentSampleProvider) != null) {
      ref.read(componentSampleProvider.notifier).close();
      return KeyEventResult.handled;
    }
    if (ref.read(strokeSelectionProvider).local != null) {
      ref.read(strokeSelectionProvider.notifier).close();
      return KeyEventResult.handled;
    }
  }

  if (_handleDeleteKey(ref, event)) return KeyEventResult.handled;

  final action = _actionOf(event, keys);
  if (action == null) return KeyEventResult.ignored;

  return _handleAction(ref, action, event, inCrop);
}

KeyEventResult _handleAction(
  WidgetRef ref,
  AppAction action,
  KeyEvent event,
  bool inCrop,
) {
  // Starts on key down. [_releaseHeld] handles the release.
  if (action == AppAction.compareHold) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    ref.read(compareBypassProvider.notifier).set(true);
    return KeyEventResult.handled;
  }

  if (action == AppAction.panHold) {
    // With Ctrl, ⌘ or Alt it is another shortcut. Alt + Space opens the window menu on Windows, and
    // the release of Space does not arrive while it is open.
    final modified = _ctrlPressed || HardwareKeyboard.instance.isAltPressed;
    if (event is KeyDownEvent && !modified && ref.read(previewZoomTargetProvider).isAvailable) {
      ref.read(previewPanHoldProvider.notifier).set(true);
    }
    // Repeats while held are handled too: a stray Space would press the focused button.
    return ref.read(previewPanHoldProvider) ? KeyEventResult.handled : KeyEventResult.ignored;
  }

  if (action == AppAction.zoomToggle) return _zoom(ref, event, PreviewZoomCommand.toggle);

  if (_brushActions.contains(action)) return _changeBrush(ref, event, more: action == AppAction.brushLarger);

  // Only the keys for the next and previous photo go on while held.
  final held = event is KeyRepeatEvent && (action == AppAction.nextImage || action == AppAction.prevImage);
  if (event is! KeyDownEvent && !held) return KeyEventResult.ignored;

  switch (action) {
    case AppAction.toggleFullscreen:
      final cur = ref.read(fullscreenPreviewProvider);
      ref.read(fullscreenPreviewProvider.notifier).set(!cur);
      return KeyEventResult.handled;

    case AppAction.enterCrop:
      if (!inCrop) {
        enterCropMode(ref);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;

    case AppAction.rate0:
    case AppAction.rate1:
    case AppAction.rate2:
    case AppAction.rate3:
    case AppAction.rate4:
    case AppAction.rate5:
      if (inCrop) return KeyEventResult.ignored;
      final activePath = ref.read(activeShotPathProvider);
      if (activePath == null) return KeyEventResult.ignored;
      final rating = action.index - AppAction.rate0.index;
      ref.read(shotsNotifierProvider.notifier).updateRating(activePath, rating);
      return KeyEventResult.handled;

    case AppAction.flagPick:
      if (inCrop) return KeyEventResult.ignored;
      return _toggleFlag(ref, ShotFlag.pick);

    case AppAction.flagReject:
      if (inCrop) return KeyEventResult.ignored;
      return _toggleFlag(ref, ShotFlag.reject);

    case AppAction.nextImage:
      if (inCrop) return KeyEventResult.ignored;
      return _switchImage(ref, 1, held: held);

    case AppAction.prevImage:
      if (inCrop) return KeyEventResult.ignored;
      return _switchImage(ref, -1, held: held);

    case AppAction.toggleMaskOverlay:
      // Only on the local adjustment, dodge / burn and sponge pages, which have a mask hint.
      if (inCrop || !kMaskOverlayTools.contains(ref.read(developToolProvider))) {
        return KeyEventResult.ignored;
      }
      ref.read(maskOverlayVisibleProvider.notifier).toggle();
      return KeyEventResult.handled;

    case AppAction.compareHold:
    case AppAction.zoomToggle:
    case AppAction.panHold:
    case AppAction.brushSmaller:
    case AppAction.brushLarger:
      return KeyEventResult.ignored;
  }
}

/// How long a held key leaves each photo on screen.
const _heldStay = Duration(milliseconds: 250);

/// Runs for [_heldStay] from the first repeat that finds the photo on screen.
Timer? _stay;

/// Opens the next ([delta] 1) or the previous photo (-1).
///
/// While the key is [held], each photo has to appear first, because the decode of a JPEG cannot be
/// cancelled, and it ends at the last photo instead of starting over.
KeyEventResult _switchImage(WidgetRef ref, int delta, {required bool held}) {
  // During a stroke or a drag, stay on this photo but do not pass the key on either.
  if (ref.read(renderSchedulerProvider).interacting) return KeyEventResult.handled;
  final shots = ref.read(shotsNotifierProvider);
  if (shots.isEmpty) return KeyEventResult.ignored;
  final visible = ref.read(filteredShotsProvider);
  if (visible.isEmpty) return KeyEventResult.ignored;
  final active = ref.read(activeShotPathProvider);
  if (held) {
    if (active == (delta > 0 ? visible.last : visible.first).path) return KeyEventResult.handled;
    if (ref.read(imageNotifierProvider).isLoading || ref.read(viewportRenderProvider.notifier).awaitsBase) {
      return KeyEventResult.handled;
    }
    if ((_stay ??= Timer(_heldStay, () {})).isActive) return KeyEventResult.handled;
  }
  _stay = null;
  // Start with the first photo when none is selected.
  final next = active == null ? visible.first.path : stepVisible(shots, visible, active, delta);
  if (next == null) return KeyEventResult.ignored;
  if (next != active) ref.read(selectShotProvider)(visible.firstWhere((s) => s.path == next));
  return KeyEventResult.handled;
}

KeyEventResult _toggleFlag(WidgetRef ref, ShotFlag flag) {
  final active = ref.read(activeShotPathProvider);
  if (active == null) return KeyEventResult.ignored;
  final cur = ref.read(activeShotProvider);
  final next = cur?.flag == flag ? ShotFlag.none : flag;
  ref.read(shotsNotifierProvider.notifier).updateFlag(active, next);
  return KeyEventResult.handled;
}
