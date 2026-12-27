import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/color/color_distance.dart';
import '../../core/document/document.dart';
import '../../render/graph/v2/mask_fold.dart';
import '../document/document_state.dart';
import '../render/viewport_render_state.dart';
import 'color_picker_state.dart';
import 'crop_state.dart';
import 'develop_tool_state.dart';
import 'local_state.dart';

/// Which component of which local adjustment is being sampled.
@immutable
class ComponentSampleTarget {
  final NodeId local, component;
  const ComponentSampleTarget(this.local, this.component);

  @override
  bool operator ==(Object other) =>
      other is ComponentSampleTarget && other.local == local && other.component == component;

  @override
  int get hashCode => Object.hash(local, component);
}

/// Luminance range after sampling luminance [y] (0–1): y ± 0.10 within 0–1, feather 0.10. All three
/// are multiples of 0.01. Does not depend on the previous curve.
LumCustomCurve sampledLumRange(double y) {
  final c = (y.clamp(0.0, 1.0) * 100).round();
  return LumCustomCurve(lo: math.max(0, c - 10) / 100, hi: math.min(100, c + 10) / 100, feather: 0.10);
}

/// Adds the average color [rgb] (encoded values, rounded to four decimals) to color range [c].
/// Returns [c] when it is full.
ColorRangeComponent withSampledColor(ColorRangeComponent c, ({double r, double g, double b}) rgb) {
  if (c.samples.length >= kColorRangeMaxSamples) return c;
  double round(double v) => (v.clamp(0.0, 1.0) * 1e4).round() / 1e4;
  return c.copyWith(
    samples: [
      ...c.samples,
      [round(rgb.r), round(rgb.g), round(rgb.b)],
    ],
  );
}

/// Writes the average color [rgb] (encoded values) to [c]. Returns the same object when it is full
/// or cannot be sampled.
MaskComponent applySampledColor(MaskComponent c, ({double r, double g, double b}) rgb) => switch (c) {
  LuminanceRangeComponent() => c.copyWith(curve: sampledLumRange(MaskFoldItem.luminance(rgb.r, rgb.g, rgb.b))),
  ColorRangeComponent() => withSampledColor(c, rgb),
  _ => c,
};

/// Sampling on the photo: the component being sampled, null when off.
///
/// While on, the photo can only be sampled, without brush or handles. Turns itself off after one
/// sample. Exclusive with the color picker in the top bar.
///
/// Also turns off when the photo, selected local adjustment or component changes or disappears, the
/// document becomes read-only, the page changes, or crop opens.
class ComponentSampleNotifier extends Notifier<ComponentSampleTarget?> {
  /// Raised on every press and when turned off: a reading that is not the latest is dropped.
  int _seq = 0;

  @override
  ComponentSampleTarget? build() {
    ref.listen(documentProvider.select((s) => s.path), (_, _) => close());
    ref.listen(documentProvider.select((s) => s.readOnly), (_, readOnly) {
      if (readOnly) close();
    });
    ref.listen(documentProvider.select((s) => s.doc), (_, doc) {
      final t = state;
      if (t != null && doc?.localById(t.local)?.componentById(t.component) == null) close();
    });
    ref.listen(selectedLocalIdProvider, (_, _) => close());
    ref.listen(selectedComponentIdProvider, (_, _) => close());
    ref.listen(developToolProvider, (_, _) => close());
    ref.listen(cropEditModeProvider, (_, on) {
      if (on) close();
    });
    ref.listen(colorPickerModeProvider, (_, on) {
      if (on) close();
    });
    return null;
  }

  /// Handles the "Sample" button: turns off for this component, otherwise on, which turns the color
  /// picker off.
  void toggle(NodeId local, NodeId component) {
    final target = ComponentSampleTarget(local, component);
    if (state == target) return close();
    _seq++;
    ref.read(colorPickerModeProvider.notifier).set(false);
    state = target;
  }

  void close() {
    _seq++;
    if (state != null) state = null;
  }

  /// Another press on the photo: invalidates a pending reading.
  void pressed() => _seq++;

  /// Samples at [at] (output pixels at L0), writes the color to the component as one history entry,
  /// and turns off.
  ///
  /// Stays on until the reading is there. Writes nothing when it was pressed again, turned off, the
  /// photo changed, the document became read-only, or the reading fails.
  Future<void> take(ui.Offset at) async {
    final target = state;
    if (target == null) return;
    final path = ref.read(documentProvider).path;
    final seq = ++_seq;
    final rgb = await ref.read(viewportRenderProvider.notifier).sampleDeveloped(at);
    if (rgb == null || !ref.mounted || seq != _seq || state != target) return;
    final now = ref.read(documentProvider);
    if (now.readOnly || now.path != path) return;
    ref
        .read(documentProvider.notifier)
        .apply(
          (d) =>
              d.updateLocal(target.local, (l) => l.updateComponent(target.component, (c) => applySampledColor(c, rgb))),
          labelKeys: const ['local'],
        );
    close();
  }
}

final componentSampleProvider = NotifierProvider<ComponentSampleNotifier, ComponentSampleTarget?>(
  ComponentSampleNotifier.new,
);
