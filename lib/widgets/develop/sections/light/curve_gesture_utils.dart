import 'package:flutter/material.dart';

import '../../../../core/document/document.dart';
import '../../../../core/models/rgb_curves.dart';
import '../../../../core/models/tone_curve.dart';
import '../../../../state/providers.dart';
import '../../../../utils/throttler.dart';

// Channels: 0 = RGB, 1 = R, 2 = G, 3 = B, 4 = luminance.

ToneCurve curveOfChannel(RgbCurves c, int channel) => switch (channel) {
  1 => c.red,
  2 => c.green,
  3 => c.blue,
  4 => c.luminance,
  _ => c.master,
};

RgbCurves withCurveChannel(RgbCurves c, int channel, ToneCurve nc) => switch (channel) {
  1 => c.copyWith(red: nc),
  2 => c.copyWith(green: nc),
  3 => c.copyWith(blue: nc),
  4 => c.copyWith(luminance: nc),
  _ => c.copyWith(master: nc),
};

/// A change without a drag (add, delete, reset) is one history entry.
void editCurve(DocumentNotifier docs, int channel, ToneCurve next) => docs.edit(
  (d) => _withCurve(d, channel, next),
  labelKeys: const ['curve'],
);

EditDocument _withCurve(EditDocument d, int channel, ToneCurve next) => d.copyWith(
  develop: d.develop.copyWith(curves: withCurveChannel(d.develop.curves, channel, next)),
);

/// Drag of a curve point: one transaction and one channel from press to release. When the
/// transaction is gone (another photo, undo, a write from elsewhere), the rest is dropped.
class CurvePointDrag {
  CurvePointDrag(this._docs, this._scheduler);

  final DocumentNotifier _docs;
  final RenderScheduler _scheduler;
  final _throttle = Throttler<ToneCurve>();
  ({int tx, int point, int channel})? _held;

  /// Does nothing when [point] is null (no point hit).
  void start(int? point, int channel) {
    end();
    if (point == null) return;
    final tx = _docs.begin(labelKeys: const ['curve']);
    if (tx == null) return;
    _held = (tx: tx, point: point, channel: channel);
    _scheduler.handleDragBegan();
  }

  /// [curve] is the one now drawn.
  void update(Offset local, Size size, ToneCurve curve) {
    final next = handlePanUpdate(local, size, curve, _held?.point);
    if (next != null) _throttle.throttle(next, _write);
  }

  void _write(ToneCurve next) {
    final held = _held;
    if (held == null) return;
    if (!_docs.previewIn(held.tx, (d) => _withCurve(d, held.channel, next))) _release();
  }

  /// On release or cancel, and before the channel changes.
  void end() {
    _throttle.flush(_write);
    final held = _held;
    if (held == null) return;
    _docs.commitIn(held.tx);
    _release();
  }

  /// Call from dispose of the widget.
  void dispose() {
    final held = _held;
    if (held != null) {
      _docs.commitAfterUnmount(held.tx);
      _release();
    }
    _throttle.dispose();
  }

  void _release() {
    _held = null;
    _throttle.cancel();
    _scheduler.handleDragEnded();
  }
}

// Coordinates and gestures.

/// Local pixels → normalized [0, 1].
Offset2 toNorm(Offset local, Size size) => Offset2(
  (local.dx / size.width).clamp(0.0, 1.0),
  (1 - local.dy / size.height).clamp(0.0, 1.0),
);

/// Normalized point → pixels.
Offset toScreen(Offset2 p, Size size) =>
    Offset(p.x * size.width, (1 - p.y) * size.height);

/// Index of the control point near [local], null without one.
int? hitTest(
  Offset local,
  Size size,
  ToneCurve curve, {
  double hitRadius = 22.0,
}) {
  for (int i = 0; i < curve.points.length; i++) {
    if ((toScreen(curve.points[i], size) - local).distance < hitRadius) {
      return i;
    }
  }
  return null;
}

/// Adds a control point and returns the new [ToneCurve]. Null when [local] hits an existing one.
ToneCurve? handleTapUp(Offset local, Size size, ToneCurve curve) {
  if (hitTest(local, size, curve) != null) return null;
  final n = toNorm(local, size);
  final pts = [...curve.points, Offset2(n.x, n.y)]
    ..sort((a, b) => a.x.compareTo(b.x));
  return ToneCurve(pts);
}

/// Moves a control point and returns the new [ToneCurve]. Null when [dragIndex] is null or the
/// curve no longer has that point.
ToneCurve? handlePanUpdate(
  Offset local,
  Size size,
  ToneCurve curve,
  int? dragIndex,
) {
  if (dragIndex == null || dragIndex >= curve.points.length) return null;
  final n = toNorm(local, size);
  final pts = [...curve.points];
  final isFirst = dragIndex == 0, isLast = dragIndex == pts.length - 1;
  double nx;
  if (isFirst) {
    nx = 0.0;
  } else if (isLast) {
    nx = 1.0;
  } else {
    // With the neighbors less than 0.02 apart there is no room to the side: move only up and down.
    final from = pts[dragIndex - 1].x + 0.01, to = pts[dragIndex + 1].x - 0.01;
    nx = from <= to ? n.x.clamp(from, to) : pts[dragIndex].x;
  }
  pts[dragIndex] = Offset2(nx, n.y);
  return ToneCurve(pts);
}

/// Deletes a control point and returns the new [ToneCurve]. The first and last cannot be deleted.
ToneCurve? handleLongPress(Offset local, Size size, ToneCurve curve) {
  final hit = hitTest(local, size, curve);
  if (hit == null || hit == 0 || hit == curve.points.length - 1) return null;
  final pts = [...curve.points]..removeAt(hit);
  return ToneCurve(pts);
}
