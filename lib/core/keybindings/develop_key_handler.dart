import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app_action.dart';
import '../models/tethered_shot.dart';
import '../../state/providers.dart';

/// 焦点在能打字的文字框里（只读的不算）
bool isTypingText() {
  final field = FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<EditableText>();
  return field != null && !field.readOnly;
}

/// 按住型动作全部放开：松开的事件可能再也收不到的时候（应用离开、焦点去了别的页面）
void releaseHeldActions(WidgetRef ref) {
  if (ref.read(compareBypassProvider)) ref.read(compareBypassProvider.notifier).set(false);
}

/// [key] 是某个正按着的按住型动作的键：放开它。松开在哪里都要处理（文字框里、全屏里、裁剪编辑里），不看别的条件
bool _releaseHeld(WidgetRef ref, LogicalKeyboardKey key, KeybindingState keys) {
  if (keys.actionFor(key) == AppAction.compareHold && ref.read(compareBypassProvider)) {
    ref.read(compareBypassProvider.notifier).set(false);
    return true;
  }
  return false;
}

/// 全屏预览里的键盘事件：Esc 退出，按住型动作的松开；别的键不认
KeyEventResult handleFullscreenKeyEvent(WidgetRef ref, KeyEvent event, KeybindingState keys) {
  if (event is KeyUpEvent && _releaseHeld(ref, event.logicalKey, keys)) return KeyEventResult.handled;
  if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) {
    ref.read(fullscreenPreviewProvider.notifier).set(false);
    return KeyEventResult.handled;
  }
  return KeyEventResult.ignored;
}

/// 处理 develop 界面的键盘事件，从 [DevelopScreen] 的 build 中调用：
/// ```dart
/// Focus(onKeyEvent: (_, e) => handleDevelopKeyEvent(ref, e, keys))
/// ```
KeyEventResult handleDevelopKeyEvent(
  WidgetRef ref,
  KeyEvent event,
  KeybindingState keys,
) {
  if (event is KeyUpEvent && _releaseHeld(ref, event.logicalKey, keys)) return KeyEventResult.handled;

  // 在文字框里打字：键都是文字框的（Ctrl + Z 撤销的是打的字）
  if (isTypingText()) return KeyEventResult.ignored;

  final ctrl =
      HardwareKeyboard.instance.isControlPressed ||
      HardwareKeyboard.instance.isMetaPressed;

  // Ctrl+Z / Ctrl+Shift+Z
  if (event is KeyDownEvent &&
      ctrl &&
      event.logicalKey == LogicalKeyboardKey.keyZ) {
    final n = ref.read(documentProvider.notifier);
    HardwareKeyboard.instance.isShiftPressed ? n.redo() : n.undo();
    return KeyEventResult.handled;
  }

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

  // 自定义动作
  final action = keys.actionFor(event.logicalKey);
  if (action == null) return KeyEventResult.ignored;

  // hold 型动作允许修饰键
  // 其他动作在有修饰键时不响应
  if (!action.isHold &&
      (ctrl ||
          HardwareKeyboard.instance.isShiftPressed ||
          HardwareKeyboard.instance.isAltPressed)) {
    return KeyEventResult.ignored;
  }

  return _handleAction(ref, action, event, inCrop);
}

KeyEventResult _handleAction(
  WidgetRef ref,
  AppAction action,
  KeyEvent event,
  bool inCrop,
) {
  // hold：按下时开始，松开见 [_releaseHeld]
  if (action == AppAction.compareHold) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    ref.read(compareBypassProvider.notifier).set(true);
    return KeyEventResult.handled;
  }

  if (event is! KeyDownEvent) return KeyEventResult.ignored;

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
      return _switchImage(ref, 1);

    case AppAction.prevImage:
      if (inCrop) return KeyEventResult.ignored;
      return _switchImage(ref, -1);

    case AppAction.toggleMaskOverlay:
      // 只在局部调整、减淡 / 加深、海绵页面上（那里才有蒙版提示）
      if (inCrop || !kMaskOverlayTools.contains(ref.read(developToolProvider))) {
        return KeyEventResult.ignored;
      }
      ref.read(maskOverlayVisibleProvider.notifier).toggle();
      return KeyEventResult.handled;

    case AppAction.compareHold:
      return KeyEventResult.ignored;
  }
}

KeyEventResult _switchImage(WidgetRef ref, int delta) {
  final shots = ref.read(shotsNotifierProvider);
  if (shots.isEmpty) return KeyEventResult.ignored;
  final activePath = ref.read(activeShotPathProvider);
  if (activePath == null) {
    // 无选中图时选第一张
    ref.read(selectShotProvider)(shots.first);
    return KeyEventResult.handled;
  }
  final idx = shots.indexWhere((s) => s.path == activePath);
  if (idx < 0) return KeyEventResult.ignored;
  final nextIdx = (idx + delta) % shots.length;
  ref.read(selectShotProvider)(shots[nextIdx]);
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
