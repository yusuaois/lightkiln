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
  if (ref.read(previewPanHoldProvider)) ref.read(previewPanHoldProvider.notifier).set(false);
  ref.read(compareViewModeProvider.notifier).endHold();
}

/// [key] 是某个正按着的按住型动作的键：放开它。松开在哪里都要处理（文字框里、全屏里、裁剪编辑里），不看别的条件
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

/// 全屏里也认的动作
const _fullscreenActions = {
  AppAction.toggleFullscreen,
  AppAction.zoomToggle,
  AppAction.panHold,
  AppAction.brushSmaller,
  AppAction.brushLarger,
};

/// 全屏预览里的键盘事件：Esc 和全屏键退出，撤销、重做、看图的键照常，按住型动作的松开；别的键不认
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

/// 这一下是哪个动作：键绑着的那个，或者按着 AltGr 打出了那个键的字符。没有、被修饰键挡掉时为 null
AppAction? _actionOf(KeyEvent event, KeybindingState keys) {
  final typed = _typedWithAltGr(event, keys);
  final action = typed ?? keys.actionFor(event.logicalKey);
  // hold 型动作允许修饰键，其他动作在有修饰键时不响应；画笔的两个加 Shift 是改硬度
  if (action == null || action.isHold) return action;
  if (typed == null && (_ctrlPressed || HardwareKeyboard.instance.isAltPressed)) return null;
  return HardwareKeyboard.instance.isShiftPressed && !_brushActions.contains(action) ? null : action;
}

/// 有的键盘上方括号这类字符要按着 AltGr（Ctrl + Alt，或者右 Alt）打，逻辑键是数字：打出来的字符是哪个动作绑的键的，
/// 就算按了那个键。字符就是这个键自己的不算（Ctrl + Alt + 0 不是评分）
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

/// 画笔变小、变大，加按 Shift 改硬度；按住不放连着变
KeyEventResult _changeBrush(WidgetRef ref, KeyEvent event, {required bool more}) {
  if (event is KeyUpEvent) return KeyEventResult.ignored;
  final brush = ref.read(activeBrushProvider).current;
  if (brush == null) return KeyEventResult.ignored;
  // 一笔正在画、正在拖滑块：不变，也不漏给别的控件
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

/// Ctrl / ⌘ 加这些键。加号在有的键盘上是单独一个键、有的要按 Shift，都认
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

/// 缩放的组合键；不是时返回 null
KeyEventResult? _handleZoomKey(WidgetRef ref, KeyEvent event) {
  final command = _zoomKeys[event.logicalKey];
  // 同时按着 Alt 的不认：有的键盘上 AltGr 就是 Ctrl + Alt，那是在打别的字符
  if (command == null || !_ctrlPressed || HardwareKeyboard.instance.isAltPressed || event is KeyUpEvent) return null;
  return _zoom(ref, event, command);
}

/// Ctrl + Z 撤销、Ctrl + Shift + Z 重做；不是时返回 false。一笔正在画、正在拖滑块、裁剪开着（顶栏的按钮也是灰的）：
/// 算处理了、不做
bool _handleUndoKey(WidgetRef ref, KeyEvent event) {
  if (event is! KeyDownEvent || !_ctrlPressed || event.logicalKey != LogicalKeyboardKey.keyZ) return false;
  if (ref.read(renderSchedulerProvider).interacting || ref.read(cropEditModeProvider)) return true;
  final doc = ref.read(documentProvider.notifier);
  HardwareKeyboard.instance.isShiftPressed ? doc.redo() : doc.undo();
  return true;
}

final _deleteKeys = {LogicalKeyboardKey.delete, LogicalKeyboardKey.backspace};

/// 最近一次按下时用来删笔画的键：它接着来的重复和松开也算处理了
LogicalKeyboardKey? _deleteHeld;

/// Delete、Backspace 删掉选中的一笔，先于绑着它们的动作；不是时返回 false。一笔正在画、正在拖滑块：算处理了、不做。
/// 删完就没有选中的了，按住不放来的重复和松开也算处理了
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

/// 只在按下时做；按住不放来的重复算处理了、不做事
KeyEventResult _zoom(WidgetRef ref, KeyEvent event, PreviewZoomCommand command) {
  final target = ref.read(previewZoomTargetProvider);
  final done = event is KeyDownEvent ? target.run(command) : event is KeyRepeatEvent && target.isAvailable;
  return done ? KeyEventResult.handled : KeyEventResult.ignored;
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

  // Esc：收起在照片上取样；没有取样时收起改画过的笔画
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

  // 自定义动作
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
  // hold：按下时开始，松开见 [_releaseHeld]
  if (action == AppAction.compareHold) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    ref.read(compareBypassProvider.notifier).set(true);
    return KeyEventResult.handled;
  }

  if (action == AppAction.panHold) {
    // 按着 Ctrl、⌘、Alt 的是别的组合键（Alt + 空格是 Windows 的窗口菜单，它开着时空格的松开收不到）
    final modified = _ctrlPressed || HardwareKeyboard.instance.isAltPressed;
    if (event is KeyDownEvent && !modified && ref.read(previewZoomTargetProvider).isAvailable) {
      ref.read(previewPanHoldProvider.notifier).set(true);
    }
    // 按着时来的重复也算处理了：空格漏出去会按下有焦点的按钮
    return ref.read(previewPanHoldProvider) ? KeyEventResult.handled : KeyEventResult.ignored;
  }

  if (action == AppAction.zoomToggle) return _zoom(ref, event, PreviewZoomCommand.toggle);

  if (_brushActions.contains(action)) return _changeBrush(ref, event, more: action == AppAction.brushLarger);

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
    case AppAction.zoomToggle:
    case AppAction.panHold:
    case AppAction.brushSmaller:
    case AppAction.brushLarger:
      return KeyEventResult.ignored;
  }
}

KeyEventResult _switchImage(WidgetRef ref, int delta) {
  // 一笔正在画、正在拖：不换，也不漏给别的控件
  if (ref.read(renderSchedulerProvider).interacting) return KeyEventResult.handled;
  final shots = ref.read(shotsNotifierProvider);
  if (shots.isEmpty) return KeyEventResult.ignored;
  final visible = ref.read(filteredShotsProvider);
  if (visible.isEmpty) return KeyEventResult.ignored;
  final active = ref.read(activeShotPathProvider);
  // 无选中图时选第一张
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
