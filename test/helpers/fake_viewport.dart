// Stand-in for the viewport's scheduling. The local adjustment overlay hands a stroke in progress
// to the live* interface of `ViewportRenderNotifier`; widget tests do not render, so this class
// only records the calls. It also records which local adjustment's mask hint the overlay asks for
// ([showMask]) and the points sampled on the photo, whose colors the test supplies.
//
// Usage: `viewportRenderProvider.overrideWith(FakeViewport.new)`, then
// `FakeViewport.of(container)`.

import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/state/providers.dart';

class FakeViewport extends ViewportRenderNotifier {
  static FakeViewport of(ProviderContainer c) => c.read(viewportRenderProvider.notifier) as FakeViewport;

  /// Calls in order: arm / disarm / start / update / commit / cancel / rejected.
  final log = <String>[];

  /// The last intent reported by [liveArm] (null = the brush tool was put away) and the number of
  /// reports.
  LiveBrushIntent? armed;
  Object? armOwner;
  int arms = 0;

  /// Every stroke: its intent at pointer down, the versions handed over, and how it ended.
  final strokes = <FakeLiveStroke>[];
  FakeLiveStroke? _current;

  /// Reads the document when [liveCommit] is called. It must not contain the stroke yet: the
  /// viewport is told first, then the stroke is committed.
  EditDocument? Function()? docNow;

  /// The mask hint the overlay asks for ([showMask]) and the overlay that asked, and both kinds of
  /// calls in order (`mask:<local adjustment or null>` / `hideMask`; not in [log]).
  NodeId? maskShown;
  final maskLog = <String>[];
  Object? maskOwner;

  /// Points sampled through [sampleDeveloped], in order, in L0 output space.
  ///
  /// Without [sampleAnswer] the answer is [sampleColor], at once. With it the test decides when and
  /// what to answer (null = cannot be read).
  final samples = <ui.Offset>[];
  ({double r, double g, double b}) sampleColor = (r: 0.5, g: 0.5, b: 0.5);
  Future<({double r, double g, double b})?> Function(ui.Offset at)? sampleAnswer;

  @override
  ViewportRenderState build() => const ViewportRenderState();

  @override
  Future<({double r, double g, double b})?> sampleDeveloped(ui.Offset at) {
    samples.add(at);
    return sampleAnswer?.call(at) ?? Future.value(sampleColor);
  }

  @override
  void liveArm(LiveBrushIntent? intent, {Object? owner}) {
    log.add(intent == null ? 'arm:null' : 'arm');
    armed = intent;
    armOwner = intent == null ? null : owner;
    arms++;
  }

  @override
  void liveDisarm(Object owner) {
    log.add('disarm');
    if (identical(armOwner, owner)) {
      armed = null;
      armOwner = null;
    }
  }

  @override
  BrushStrokePlacement liveStart(LiveBrushIntent intent) {
    log.add('start');
    strokes.add(_current = FakeLiveStroke(intent));
    return intent.placement;
  }

  @override
  void liveUpdate(Stroke stroke, {List<ui.Offset>? display, double? displayWidth}) {
    log.add('update');
    _current?.updates.add(stroke);
    _current?.displays.add(display);
    _current?.displayWidths.add(displayWidth);
  }

  @override
  void liveCommit(Stroke stroke) {
    log.add('commit');
    _current
      ?..committed = stroke
      ..docAtCommit = docNow?.call();
    _current = null;
  }

  @override
  void liveCancel() {
    log.add('cancel');
    _current?.cancelled = true;
    _current = null;
  }

  @override
  void liveCancelCommitted() {
    log.add('rejected');
    if (strokes.isNotEmpty) strokes.last.rejected = true;
  }

  @override
  void showMask(NodeId? local, {Object? owner}) {
    maskLog.add('mask:${local?.value}');
    maskShown = local;
    maskOwner = local == null ? null : owner;
  }

  @override
  void hideMask(Object owner) {
    maskLog.add('hideMask');
    if (identical(maskOwner, owner)) {
      maskShown = null;
      maskOwner = null;
    }
  }
}

class FakeLiveStroke {
  /// Points in display coordinates and pen diameter in display coordinates from every liveUpdate,
  /// for the trace.
  final displays = <List<ui.Offset>?>[];
  final displayWidths = <double?>[];

  FakeLiveStroke(this.intent);
  final LiveBrushIntent intent;
  final updates = <Stroke>[];
  Stroke? committed;
  EditDocument? docAtCommit;
  bool cancelled = false;
  bool rejected = false;
}
