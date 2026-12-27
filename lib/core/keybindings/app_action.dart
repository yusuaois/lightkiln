import 'package:flutter/services.dart';

String keyDisplayName(LogicalKeyboardKey? k) {
  if (k == null) return '—';
  // Keys that have no printable label.
  const special = {0x00000020: 'Space'};
  if (k == LogicalKeyboardKey.backslash) return '\\';
  if (k == LogicalKeyboardKey.slash) return '/';
  if (k == LogicalKeyboardKey.f11) return 'F11';
  if (k == LogicalKeyboardKey.space) return 'Space';
  if (k == LogicalKeyboardKey.tab) return 'Tab';
  if (special.containsKey(k.keyId)) return special[k.keyId]!;
  if (k.keyLabel.isNotEmpty) return k.keyLabel.toUpperCase();
  return k.debugName ?? 'Key';
}

/// Actions whose key can be changed: single keys and holds.
///
/// Shortcuts with Ctrl (undo, zoom) and keys that depend on context (Esc, Enter) are not included.
enum AppAction {
  toggleFullscreen,
  compareHold, // Active while the key is held
  enterCrop,
  rate0,
  rate1,
  rate2,
  rate3,
  rate4,
  rate5,
  flagPick,
  flagReject,
  nextImage,
  prevImage,
  toggleMaskOverlay,
  zoomToggle,
  panHold, // Active while the key is held
  brushSmaller, // With Shift: hardness
  brushLarger,
}

extension AppActionMeta on AppAction {
  /// Whether the action lasts only while its key is held.
  bool get isHold => this == AppAction.compareHold || this == AppAction.panHold;

  /// Translation key of the label.
  String get labelKey => switch (this) {
    AppAction.toggleFullscreen => 'keyActFullscreen',
    AppAction.compareHold => 'keyActCompare',
    AppAction.enterCrop => 'keyActCrop',
    AppAction.rate0 => 'keyActRate0',
    AppAction.rate1 => 'keyActRate1',
    AppAction.rate2 => 'keyActRate2',
    AppAction.rate3 => 'keyActRate3',
    AppAction.rate4 => 'keyActRate4',
    AppAction.rate5 => 'keyActRate5',
    AppAction.flagPick => 'keyActFlagPick',
    AppAction.flagReject => 'keyActFlagReject',
    AppAction.nextImage => 'keyActNextImage',
    AppAction.prevImage => 'keyActPrevImage',
    AppAction.toggleMaskOverlay => 'keyActMaskOverlay',
    AppAction.zoomToggle => 'keyActZoomToggle',
    AppAction.panHold => 'keyActPanHold',
    AppAction.brushSmaller => 'keyActBrushSmaller',
    AppAction.brushLarger => 'keyActBrushLarger',
  };
}

/// Default key bindings.
const Map<AppAction, LogicalKeyboardKey> kDefaultBindings = {
  AppAction.toggleFullscreen: LogicalKeyboardKey.f11,
  AppAction.compareHold: LogicalKeyboardKey.backslash,
  AppAction.enterCrop: LogicalKeyboardKey.keyR,
  AppAction.rate0: LogicalKeyboardKey.digit0,
  AppAction.rate1: LogicalKeyboardKey.digit1,
  AppAction.rate2: LogicalKeyboardKey.digit2,
  AppAction.rate3: LogicalKeyboardKey.digit3,
  AppAction.rate4: LogicalKeyboardKey.digit4,
  AppAction.rate5: LogicalKeyboardKey.digit5,
  AppAction.flagPick: LogicalKeyboardKey.keyP,
  AppAction.flagReject: LogicalKeyboardKey.keyX,
  AppAction.nextImage: LogicalKeyboardKey.arrowDown,
  AppAction.prevImage: LogicalKeyboardKey.arrowUp,
  AppAction.toggleMaskOverlay: LogicalKeyboardKey.keyO,
  AppAction.zoomToggle: LogicalKeyboardKey.keyZ,
  AppAction.panHold: LogicalKeyboardKey.space,
  AppAction.brushSmaller: LogicalKeyboardKey.bracketLeft,
  AppAction.brushLarger: LogicalKeyboardKey.bracketRight,
};
