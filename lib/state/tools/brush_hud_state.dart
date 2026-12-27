import 'dart:ui' show Offset;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// What the notice on the photo says: size or hardness of the brush, or that the history brush has
/// no source.
enum BrushHudKind { size, hardness, noSource }

@immutable
class BrushHudNotice {
  final BrushHudKind kind;

  /// For [BrushHudKind.noSource]: where the pointer went down, in local coordinates of the brush
  /// overlay.
  final Offset? at;

  // ignore: prefer_const_constructors_in_immutables
  BrushHudNotice(this.kind, [this.at]);
}

/// The brush notice on the photo (`BrushHud`). Whoever changes size or hardness (keys, right-button
/// drag, sliders) triggers it.
///
/// It does not listen to the settings, because they also change without the user, for example when
/// switching tools.
class BrushHudNotifier extends Notifier<BrushHudNotice?> {
  @override
  BrushHudNotice? build() => null;

  void size() => state = BrushHudNotice(BrushHudKind.size);
  void hardness() => state = BrushHudNotice(BrushHudKind.hardness);

  /// The user painted at [at] without a history source.
  void noSource(Offset at) => state = BrushHudNotice(BrushHudKind.noSource, at);

  /// Hides the notice at once, on pointer down.
  void hide() {
    if (state != null) state = null;
  }
}

final brushHudProvider = NotifierProvider<BrushHudNotifier, BrushHudNotice?>(BrushHudNotifier.new);
