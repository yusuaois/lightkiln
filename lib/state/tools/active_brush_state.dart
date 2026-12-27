import 'dart:ui' show Offset;

import 'package:flutter/foundation.dart' show Listenable;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../widgets/preview/brush_cursor.dart' show BrushTip;

/// The brush on the photo, implemented by both brush overlays. Shortcuts and the like change the
/// brush only through this, without looking at the tool.
///
/// Everything is computed when asked, because overlays are reused across pages and tools and stay
/// mounted while read-only.
abstract interface class ActiveBrush {
  /// Whether a brush with an adjustable size is in use: not a click tool (smart select, subject), a
  /// page with a brush, not read-only. Also true before a source is sampled or set.
  bool get isUsable;

  /// Radius (÷ output width), its range, and the hardness (0–1).
  double get radius;
  double get radiusMin;
  double get radiusMax;
  double get hardness;
  void setRadius(double v);
  void setHardness(double v);

  /// Current size and hardness, formatted as in the panel of the brush.
  String get sizeText;
  String get hardnessText;

  /// The cursor being drawn, null without one.
  ///
  /// `at` is a point on the photo in local coordinates of the overlay, before the zoom of the
  /// preview. `ring`: a ring of the size of the brush, otherwise a cross.
  ({Offset at, bool ring})? get cursor;

  /// Notifies when [cursor] moves, appears or disappears.
  Listenable get cursorChanges;

  /// The brush tip at [at], in the coordinates of [cursor]. Null outside the domain of the
  /// geometry.
  BrushTip? tipAt(Offset at);
}

/// Overlays register when mounted and unregister when unmounted. The last one counts, because the
/// new one is mounted before the old one goes when entering or leaving fullscreen.
class ActiveBrushTarget {
  final _brushes = <ActiveBrush>[];

  void attach(ActiveBrush brush) => _brushes.add(brush);
  void detach(ActiveBrush brush) => _brushes.remove(brush);

  /// The brush in use, null without a usable one.
  ActiveBrush? get current => _brushes.isNotEmpty && _brushes.last.isUsable ? _brushes.last : null;
}

final activeBrushProvider = Provider<ActiveBrushTarget>((ref) => ActiveBrushTarget());
