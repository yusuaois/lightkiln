import 'dart:async';
import 'dart:collection';
import 'dart:developer' show Timeline;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

/// Limits the rendering work that is submitted but not yet finished by the GPU. Active only on
/// Impeller.
///
/// On Impeller `Picture.toImage` completes when the commands are submitted. When submission
/// outpaces the GPU, the work piles up and the next frame waits for all of it, so the backlog must
/// be limited, not the tiles per frame.
///
/// It works as a sliding window:
/// - Every pass, stroke draw and upload has an estimated cost ([passCost], [strokeDrawCost],
///   [uploadCost]), added when it is [submitted].
/// - Every [_kMarkMs] of cost sets a mark: a one-pixel readback of the last pass, not awaited. When
///   it completes, the work before it leaves the backlog.
/// - Before the next pass, [throttle] waits for the oldest mark while the backlog exceeds
///   [backlogMs].
/// - The rasterizer splits a stroke canvas whose draws fill a piece ([pieceFull]). The result is
///   bit-identical.
///
/// Do not wait for the GPU to run empty after each piece: recording and execution would become
/// serial. Do not calibrate the costs from how long marks take: that time includes queueing on the
/// raster thread. The costs only set the size of the window; the GPU decides how long a wait lasts.
abstract final class GpuPacer {
  /// Forces the pacer on or off in tests. Null follows the backend.
  @visibleForTesting
  static bool? debugEnabled;

  static bool get enabled => debugEnabled ?? ui.ImageFilter.isShaderFilterSupported;

  /// Maximum backlog in estimated ms: how long rendering may delay a frame, besides the piece being
  /// submitted.
  static double backlogMs = kDefaultBacklogMs;

  /// Backlog limit in normal use and while painting.
  static const double kDefaultBacklogMs = 24;
  static const double kInteractiveBacklogMs = 12;

  /// Maximum cost of the draws submitted at once for a stroke canvas, in estimated ms.
  static double get pieceMs => backlogMs * 0.5;

  /// Cost between marks in estimated ms, at most a quarter of the backlog limit.
  static const double _kMarkMs = 5;
  static double get _markMs => math.min(_kMarkMs, backlogMs * 0.25);

  /// Cost submitted since the last mark.
  static double _sinceMark = 0;

  /// Pending marks in submission order.
  static final _marks = Queue<_Mark>();
  static double _outstanding = 0;
  static int _lastDoneUs = 0;

  // ---- Statistics for tests and the performance script ----

  /// Number of marks, waits in [throttle], total and longest wait, and longest piece on the GPU, in
  /// ms.
  static int debugMarks = 0;
  static int debugWaits = 0;
  static double debugWaitedMs = 0;
  static double debugMaxWaitMs = 0;
  static double debugMaxSliceMs = 0;

  /// Number of pending marks. 0 once a render has finished and been awaited.
  @visibleForTesting
  static int get debugOutstanding => _marks.length;

  @visibleForTesting
  static void debugReset() {
    _sinceMark = 0;
    backlogMs = kDefaultBacklogMs;
    debugMarks = 0;
    debugWaits = 0;
    debugWaitedMs = 0;
    debugMaxWaitMs = 0;
    debugMaxSliceMs = 0;
  }

  // ---- Costs in ms ----

  /// Returns the GPU cost of a pass that fills [width]×[height]. The larger part of its cost is on
  /// the raster thread and does not pile up.
  static double passCost(int width, int height) => 0.3 + width * height * 0.8e-6;

  /// Cost of a stroke draw with a color gate relative to one without.
  static const gatedStrokeFactor = 1.7;

  /// Returns the GPU cost of a stroke draw covering [area] pixels.
  ///
  /// [accum] says that the stroke accumulates flow, which nearly doubles the cost per pixel.
  /// [gated] selects the shader with a color gate.
  static double strokeDrawCost(double area, {required bool accum, bool gated = false}) {
    final cost = 0.15 + area * (accum ? 1.6e-6 : 0.9e-6);
    return gated ? cost * gatedStrokeFactor : cost;
  }

  /// Returns the GPU cost of uploading [width]×[height] pixels. Most of the upload runs on other
  /// threads and does not pile up.
  static double uploadCost(int width, int height) => 0.3 + width * height * 0.6e-6;

  // ---- Accounting ----

  /// Records a submitted pass or upload with the given [cost]. [image] is its result and may be
  /// used for a mark; the caller disposes it as usual.
  static void submitted(ui.Image image, double cost) {
    if (!enabled) return;
    _sinceMark += cost;
    if (_sinceMark >= _markMs) _mark(image);
  }

  /// Records a cost without setting a mark, for a `deferred` pass. The pass that reads its result
  /// sets the mark.
  static void deferred(double cost) {
    if (!enabled) return;
    _sinceMark += cost;
  }

  /// Whether a stroke canvas with draws of [strokeCost] should be rasterized before more are added.
  ///
  /// Each split costs an extra full pass ([canvasCost]), so a piece is at least three times that.
  static bool pieceFull(double strokeCost, {required double canvasCost}) =>
      enabled && strokeCost >= pieceMs && strokeCost >= 3 * canvasCost;

  /// Completes with the oldest mark, or is null while the backlog is within [backlogMs]. Ask again
  /// afterwards.
  static Future<void>? get gate {
    if (!enabled || _marks.isEmpty) return null;
    if (_outstanding + _sinceMark <= backlogMs) return null;
    return _marks.first.done.future;
  }

  /// Waits until the backlog is within the limit. [rasterizePass] calls it before submitting.
  static Future<void> throttle() async {
    var g = gate;
    if (g == null) return;
    final t0 = Timeline.now;
    while (g != null) {
      await g;
      g = gate;
    }
    final waited = (Timeline.now - t0) / 1000.0;
    debugWaits++;
    debugWaitedMs += waited;
    if (waited > debugMaxWaitMs) debugMaxWaitMs = waited;
  }

  /// Waits until the GPU has finished [image] and everything before it, so that the frame showing
  /// it does not wait.
  ///
  /// The caller owns [image]; on an error it is disposed here.
  static Future<ui.Image> settled(ui.Image image) async {
    if (!enabled) return image;
    try {
      await whenDone(image);
    } catch (_) {
      image.dispose();
      rethrow;
    }
    return image;
  }

  /// Completes when the GPU has finished [image] and everything before it.
  ///
  /// Callers can submit more work meanwhile. Stopping for each tile would make recording and
  /// execution serial.
  static Future<void> whenDone(ui.Image image) {
    if (!enabled) return Future.value();
    _mark(image);
    return _marks.last.done.future;
  }

  static void _mark(ui.Image after) {
    final m = _Mark(_sinceMark, Timeline.now);
    _sinceMark = 0;
    _marks.add(m);
    _outstanding += m.cost;
    debugMarks++;
    gpuSync(after).then((_) => _finish(m), onError: (Object _) => _finish(m));
  }

  static void _finish(_Mark m) {
    if (m.done.isCompleted) return;
    final now = Timeline.now;
    // The queue is first in, first out: everything before this mark is done too.
    while (_marks.isNotEmpty) {
      final head = _marks.removeFirst();
      _outstanding -= head.cost;
      if (!head.done.isCompleted) head.done.complete();
      if (identical(head, m)) break;
    }
    if (_marks.isEmpty) _outstanding = 0;
    // GPU time of this piece: from the end of the previous one, or from its submission when the GPU
    // was idle.
    final sliceMs = (now - math.max(_lastDoneUs, m.submittedUs)) / 1000.0;
    _lastDoneUs = now;
    if (sliceMs > debugMaxSliceMs) debugMaxSliceMs = sliceMs;
  }

  /// Waits until the GPU has executed the commands that produce [image] and everything before it.
  ///
  /// Draws one pixel of it into a 1×1 image and reads that back; on Impeller only a readback waits
  /// for the GPU. [image] may be disposed as soon as this call returns its future. `toImageSync`
  /// hands everything to the raster thread at once, without another turn of a busy UI thread.
  static Future<void> gpuSync(ui.Image image) async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawImageRect(
      image,
      const ui.Rect.fromLTWH(0, 0, 1, 1),
      const ui.Rect.fromLTWH(0, 0, 1, 1),
      ui.Paint(),
    );
    final picture = recorder.endRecording();
    final ui.Image probe;
    try {
      probe = picture.toImageSync(1, 1);
    } finally {
      picture.dispose();
    }
    try {
      await probe.toByteData(format: ui.ImageByteFormat.rawRgba);
    } finally {
      probe.dispose();
    }
  }
}

/// A mark: [done] completes when the GPU gets here, after work of [cost].
final class _Mark {
  final double cost;
  final int submittedUs;
  final done = Completer<void>();
  _Mark(this.cost, this.submittedUs);
}
