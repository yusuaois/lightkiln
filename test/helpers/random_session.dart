// Random edit sequences for the random tests.
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:lightkiln/core/color/color_distance.dart';
import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/models/grain_params.dart';
import 'package:lightkiln/core/models/hsl_bands.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:lightkiln/core/models/rgb_curves.dart';
import 'package:lightkiln/core/models/tone_curve.dart';
import 'package:lightkiln/core/registry/retouch_tools.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import 'doc_v2_samples.dart';
import 'live_strokes.dart';

/// State of one random editing session: makes random edits ([step]) to a document and keeps the
/// undo history, the current LOD and the visible tiles.
///
/// Shared by the random tests of the render cache (`render_cache_random_test.dart`) and of the
/// scheduler (`schedule_random_test.dart`). The same seed always does the same, so a failure can be
/// replayed from the seed, the step and [log].
class RandomEditSession {
  /// Size of the source image.
  final int w, h;
  final math.Random rnd;
  EditDocument doc;

  /// Undo history: every document so far. [at] is the current position.
  final history = <EditDocument>[];
  int at = 0;
  int lod = 0;

  /// The visible tiles are a 3×2 block that starts at (vx, vy), clipped to the layer.
  int vx = 0, vy = 0;
  int _id = 0;
  final log = <String>[];

  /// Random components are picked from the first this many kinds, in the order of [component].
  /// Color ranges are off by default, so existing seeds keep doing the same.
  final int componentKinds;

  /// Whether brush edits include changing the hardness and editing one stroke over several steps.
  /// Off by default, so existing seeds keep doing the same.
  final bool strokeEdits;

  /// The stroke being edited over several steps, and the steps left. [step] does nothing else
  /// meanwhile.
  ({NodeId local, NodeId comp, NodeId stroke})? _editing;
  int strokeEditsLeft = 0;

  RandomEditSession(
    int seed,
    this.doc, {
    required this.w,
    required this.h,
    this.componentKinds = 5,
    this.strokeEdits = false,
  }) : rnd = math.Random(seed) {
    history.add(doc);
  }

  String id(String p) => '${p}_${_id++}';
  double r(double a, double b) => a + (b - a) * rnd.nextDouble();
  T pick<T>(List<T> l) => l[rnd.nextInt(l.length)];
  Vec2 point() => Vec2(r(10, w - 10), r(10, h - 10));

  void commit(String what, EditDocument next) {
    log.add(what);
    if (identical(next, doc)) return;
    doc = next;
    history
      ..removeRange(at + 1, history.length)
      ..add(next);
    at = history.length - 1;
  }

  Stroke stroke({double maxRadius = 28}) {
    var p = point();
    final pts = <Vec2>[p];
    for (var i = 0, n = rnd.nextInt(12); i < n; i++) {
      p = Vec2((p.x + r(-25, 25)).clamp(0, w.toDouble()), (p.y + r(-25, 25)).clamp(0, h.toDouble()));
      pts.add(p);
    }
    return strokeOf(
      id('s'),
      pts,
      radius: r(3, maxRadius),
      hardness: rnd.nextDouble(),
      flow: rnd.nextBool() ? 1 : r(0.2, 0.9),
      opacity: rnd.nextInt(4) == 0 ? r(0.3, 0.9) : 1,
      mode: rnd.nextInt(5) == 0 ? StrokeMode.erase : StrokeMode.paint,
    );
  }

  List<LocalAdjustment> get editableLocals => [for (final l in doc.locals) if (!l.isPlaceholder) l];

  /// Where a live stroke lands: a random local adjustment with a brush component and one of its
  /// brush components, or null when there is none.
  ({NodeId local, NodeId comp})? brushTarget() {
    final withBrush = [
      for (final l in editableLocals)
        if (l.components.any((c) => c is BrushComponent)) l,
    ];
    if (withBrush.isEmpty) return null;
    final l = pick(withBrush);
    return (local: l.id, comp: pick(l.components.whereType<BrushComponent>().toList()).id);
  }

  /// A live stroke: a random walk of [points] points.
  Stroke liveStroke(int points) => walkStroke(
    rnd.nextInt(1 << 30),
    point(),
    within: ui.Rect.fromLTWH(8, 8, w - 16.0, h - 16.0),
    id: id('s'),
    points: points,
    step: r(2, 9),
    radius: r(3, 24),
    hardness: rnd.nextDouble(),
    flow: rnd.nextBool() ? 1 : r(0.2, 0.9),
    opacity: rnd.nextInt(4) == 0 ? r(0.3, 0.9) : 1,
    mode: rnd.nextInt(5) == 0 ? StrokeMode.erase : StrokeMode.paint,
  );

  // ---- Edits ----

  void develop() {
    final d = doc.develop;
    final next = switch (rnd.nextInt(14)) {
      0 => d.copyWith(exposure: r(-1.5, 1.5)),
      1 => d.copyWith(contrast: r(-50, 50)),
      2 => d.copyWith(highlights: r(-80, 80)),
      3 => d.copyWith(shadows: r(-80, 80)),
      4 => d.copyWith(whites: r(-50, 50)),
      5 => d.copyWith(blacks: r(-50, 50)),
      6 => d.copyWith(saturation: r(-40, 40)),
      7 => d.copyWith(vibrance: r(-40, 40)),
      8 => d.copyWith(temperature: 3500 + rnd.nextInt(5000)),
      9 => d.copyWith(tint: r(-30, 30)),
      10 => d.copyWith(
        hsl: HslBands(
          hues: [for (var i = 0; i < 8; i++) i == rnd.nextInt(8) ? r(-20, 20) : 0],
          sats: [for (var i = 0; i < 8; i++) i == rnd.nextInt(8) ? r(-30, 30) : 0],
          lums: [for (var i = 0; i < 8; i++) i == rnd.nextInt(8) ? r(-20, 20) : 0],
        ),
      ),
      11 => d.copyWith(
        curves: rnd.nextBool()
            ? RgbCurves.identity
            : RgbCurves(master: ToneCurve([const Offset2(0, 0), Offset2(0.4, r(0.25, 0.55)), const Offset2(1, 1)])),
      ),
      12 => d.copyWith(grain: GrainParams(amount: rnd.nextBool() ? 0 : r(10, 60), size: r(1, 2.5))),
      _ => d.copyWith(exposure: d.exposure + 0.05),
    };
    commit('develop', doc.copyWith(develop: next));
  }

  void detail() {
    final d = doc.develop;
    final next = switch (rnd.nextInt(6)) {
      0 => d.copyWith(denoiseLuma: rnd.nextBool() ? 0 : r(5, 80)),
      1 => d.copyWith(denoiseColor: rnd.nextBool() ? 0 : r(5, 80)),
      2 => d.copyWith(sharpenAmount: rnd.nextBool() ? 0 : r(10, 100)),
      3 => d.copyWith(sharpenRadius: r(0.5, 3)),
      4 => d.copyWith(sharpenMasking: r(0, 80)),
      _ => d.copyWith(denoiseLuma: 0, denoiseColor: 0, sharpenAmount: 0),
    };
    commit('denoise / sharpen', doc.copyWith(develop: next));
  }

  void brush() {
    final withBrush = [
      for (final l in editableLocals)
        if (l.components.any((c) => c is BrushComponent)) l,
    ];
    if (withBrush.isEmpty) return newLocal(kind: 0);
    final l = pick(withBrush);
    final c = pick(l.components.whereType<BrushComponent>().toList());
    final strokes = [...c.strokes];
    final what = rnd.nextInt(strokeEdits ? 9 : 6);
    if (what <= 2 || strokes.isEmpty) {
      strokes.add(stroke());
    } else if (what == 3) {
      strokes.removeAt(rnd.nextInt(strokes.length));
    } else if (what == 4) {
      strokes.removeLast();
    } else if (what == 5) {
      final i = rnd.nextInt(strokes.length);
      strokes[i] = strokes[i].copyWith(radius: r(3, 30), opacity: r(0.4, 1));
    } else if (what == 6) {
      final i = rnd.nextInt(strokes.length);
      strokes[i] = strokes[i].copyWith(hardness: rnd.nextDouble());
    } else {
      _editing = (local: l.id, comp: c.id, stroke: pick(strokes).id);
      strokeEditsLeft = 3 + rnd.nextInt(3);
      return editSameStroke();
    }
    commit(
      'brush $what',
      doc.updateLocal(l.id, (l) => l.updateComponent(c.id, (c) => (c as BrushComponent).copyWith(strokes: strokes))),
    );
  }

  /// Edits the current stroke once more: size, hardness or flow.
  void editSameStroke() {
    final at = _editing!;
    strokeEditsLeft--;
    commit(
      'edit the same stroke ($strokeEditsLeft left)',
      doc.updateLocal(
        at.local,
        (l) => l.updateComponent(at.comp, (c) {
          final b = c as BrushComponent, s = b.strokeById(at.stroke);
          if (s == null) return c;
          return b.replaceStroke(at.stroke, switch (rnd.nextInt(3)) {
            0 => s.copyWith(radius: r(3, 30)),
            1 => s.copyWith(hardness: rnd.nextDouble()),
            _ => s.copyWith(opacity: r(0.4, 1)),
          });
        }),
      ),
    );
  }

  MaskComponent component(int kind) => switch (kind % 6) {
    0 => BrushComponent(id: NodeId(id('c')), op: pick(MaskOp.values), strokes: [stroke(), if (rnd.nextBool()) stroke()]),
    1 => LinearGradientComponent(id: NodeId(id('c')), op: pick(MaskOp.values), start: point(), end: point()),
    2 => RadialGradientComponent(
      id: NodeId(id('c')),
      op: pick(MaskOp.values),
      center: point(),
      rx: r(20, 150),
      ry: r(20, 150),
      rotation: r(0, 3),
      feather: r(0.1, 0.9),
      inverted: rnd.nextBool(),
    ),
    3 => LuminanceRangeComponent(
      id: NodeId(id('c')),
      op: pick(MaskOp.values),
      curve: rnd.nextBool()
          ? LumPresetCurve(pick(LumPreset.values))
          : LumCustomCurve(lo: r(0, 0.4), hi: r(0.5, 1), feather: r(0.02, 0.2)),
    ),
    5 => ColorRangeComponent(
      id: NodeId(id('c')),
      op: pick(MaskOp.values),
      // Sometimes there is no color at all, which counts as if the component did not exist.
      samples: [for (var n = rnd.nextInt(kColorRangeMaxSamples + 1); n > 0; n--) [r(0, 1), r(0, 1), r(0, 1)]],
      range: r(0.3, 1),
      metric: pick(ColorMetric.values),
    ),
    _ => halfRaster(id('c'), doc.source),
  };

  void newLocal({int? kind}) {
    final comps = [
      component(kind ?? rnd.nextInt(componentKinds)),
      if (rnd.nextInt(3) == 0) component(rnd.nextInt(componentKinds)),
    ];
    commit(
      'add local adjustment',
      doc.addLocal(
        localOf(
          id('l'),
          comps,
          {pick(['exposure', 'saturation', 'contrast', 'shadows', 'temperatureShift']): r(-0.8, 0.8) * (rnd.nextBool() ? 1 : 40)},
          amount: r(0.4, 1),
          invert: rnd.nextInt(5) == 0,
        ),
      ),
    );
  }

  void local() {
    final ls = editableLocals;
    if (ls.isEmpty || rnd.nextInt(7) == 0) return newLocal();
    final l = pick(ls);
    switch (rnd.nextInt(9)) {
      case 0:
        if (ls.length > 1) return commit('remove local adjustment', doc.removeLocal(l.id));
        return commit('change amount', doc.updateLocal(l.id, (l) => l.copyWith(amount: r(0.1, 1))));
      case 1:
        return commit('change amount', doc.updateLocal(l.id, (l) => l.copyWith(amount: r(0, 1))));
      case 2:
        return commit('invert', doc.updateLocal(l.id, (l) => l.copyWith(invert: !l.invert)));
      case 3:
        return commit('toggle local adjustment', doc.updateLocal(l.id, (l) => l.copyWith(enabled: !l.enabled)));
      case 4:
        if (l.effect is! ParamsEffect) return;
        return commit('change local parameter', doc.updateLocal(l.id, (l) => l.withParam(pick(['exposure', 'highlights', 'whites']), r(-1, 1))));
      case 5:
        return commit('add component', doc.updateLocal(l.id, (l) => l.addComponent(component(rnd.nextInt(componentKinds)))));
      case 6:
        if (l.components.length < 2) return;
        return commit('remove component', doc.updateLocal(l.id, (l) => l.removeComponent(pick(l.components).id)));
      case 7:
        final c = pick(l.components);
        return commit(
          'component operation / opacity / switch',
          doc.updateLocal(
            l.id,
            (l) => l.updateComponent(
              c.id,
              (c) => switch (rnd.nextInt(3)) {
                0 => c.withHeader(op: pick(MaskOp.values)),
                1 => c.withHeader(opacity: r(0, 1)),
                _ => c.withHeader(enabled: !c.enabled),
              },
            ),
          ),
        );
      default:
        // Drag a gradient handle.
        final grads = l.components.where((c) => c is LinearGradientComponent || c is RadialGradientComponent).toList();
        if (grads.isEmpty) return;
        final g = pick(grads);
        return commit(
          'drag gradient handle',
          doc.updateLocal(
            l.id,
            (l) => l.updateComponent(
              g.id,
              (c) => switch (c) {
                LinearGradientComponent() => c.copyWith(end: point()),
                RadialGradientComponent() => c.copyWith(center: point(), rx: r(20, 150)),
                _ => c,
              },
            ),
          ),
        );
    }
  }

  void retouch() {
    final strokes = doc.retouchStrokes.toList();
    final snapshots = [for (final e in doc.snapshots.entries) if (e.value is HistorySnapshot) e.key];
    switch (rnd.nextInt(9)) {
      case 0 || 1 || 2:
        final tool = pick(['clone', 'clone', 'heal', 'spotHeal', 'spotPending', if (snapshots.isNotEmpty) 'history']);
        final s = stroke(maxRadius: 16);
        final ToolData data = switch (tool) {
          'clone' || 'heal' => OffsetToolData(Vec2(r(-120, 120), r(-80, 80))),
          'spotHeal' => SpotHealData(offset: Vec2(r(-60, 60), r(-40, 40))),
          'spotPending' => SpotHealData.pending,
          _ => HistoryToolData(snapshotId: pick(snapshots)),
        };
        return commit(
          'add retouch ($tool)',
          doc.appendRetouchStroke(
            RetouchStroke(
              stroke: tool.startsWith('spot') ? s.copyWith(points: StrokePoints.fromVecs([point()])) : s,
              toolId: tool == 'spotPending' ? 'spotHeal' : tool,
              toolVersion: 1,
              data: data,
            ),
            newLayerId: NodeId(id('r')),
          ),
        );
      case 3:
        if (strokes.isEmpty) return;
        final victim = pick(strokes);
        return commit('remove retouch stroke', doc.removeRetouchStrokesWhere((s) => identical(s, victim)));
      case 4:
        final movable = [for (final s in strokes) if (s.data is OffsetToolData) s];
        if (movable.isEmpty) return;
        final s = pick(movable);
        return commit(
          'change offset',
          doc.replaceRetouchStroke(
            s.stroke.id,
            RetouchStroke(
              stroke: s.stroke,
              toolId: s.toolId,
              toolVersion: s.toolVersion,
              data: OffsetToolData(Vec2(r(-120, 120), r(-80, 80))),
            ),
          ),
        );
      case 5 || 6:
        final layers = [for (final l in doc.retouch.layers) if (!l.isPlaceholder) l];
        if (layers.isEmpty) return;
        final l = pick(layers);
        final next = rnd.nextBool() ? l.copyWith(opacity: pick([1.0, 0.6, 0.35])) : l.copyWith(enabled: !l.enabled);
        return commit(
          'retouch layer opacity / switch',
          doc.copyWith(
            retouch: RetouchStack(
              layers: [for (final x in doc.retouch.layers) identical(x, l) ? next : x],
              extras: doc.retouch.extras,
            ),
          ),
        );
      case 7:
        // Start a new layer; later retouch strokes go into it.
        return commit(
          'new retouch layer',
          doc.copyWith(
            retouch: RetouchStack(
              layers: [
                ...doc.retouch.layers,
                RetouchLayer(
                  id: NodeId(id('r')),
                  strokes: [
                    RetouchStroke(
                      stroke: stroke(maxRadius: 14),
                      toolId: 'clone',
                      toolVersion: 1,
                      data: OffsetToolData(Vec2(r(-100, 100), r(-60, 60))),
                    ),
                  ],
                ),
              ],
              extras: doc.retouch.extras,
            ),
          ),
        );
      default:
        // Store a snapshot, which later history brushes can refer to.
        return commit(
          'store snapshot',
          doc.withSnapshot(
            NodeId(id('h')),
            HistorySnapshot(
              label: 'snap',
              at: DateTime.utc(2026, 11, 1).add(Duration(minutes: _id)),
              fromRevision: at,
              develop: doc.develop,
              retouch: doc.retouch,
            ),
          ),
        );
    }
  }

  void geometry() {
    final g = doc.geometry;
    final o = g.orient;
    OrientGeometry orient({int? turns, double? straighten, bool? flipH, bool? flipV}) => OrientGeometry(
      quarterTurns: turns ?? o.quarterTurns,
      straighten: straighten ?? o.straighten,
      flipH: flipH ?? o.flipH,
      flipV: flipV ?? o.flipV,
    );
    final next = switch (rnd.nextInt(10)) {
      0 => g.copyWith(crop: CropBox(x: r(0, 0.2), y: r(0, 0.2), width: r(0.6, 0.8), height: r(0.6, 0.8))),
      1 => g.copyWith(crop: CropBox.full),
      2 => g.copyWith(orient: orient(straighten: rnd.nextBool() ? 0 : r(-8, 8))),
      3 => g.copyWith(orient: orient(turns: (o.quarterTurns + 1) % 4)),
      4 => g.copyWith(orient: orient(flipH: !o.flipH)),
      5 => g.copyWith(orient: orient(flipV: !o.flipV)),
      6 => g.copyWith(
        perspective: rnd.nextBool()
            ? PerspectiveParams.identity
            : PerspectiveParams(topLeftX: r(0, 0.08), topRightX: r(-0.08, 0), bottomLeftY: r(-0.03, 0.03)),
      ),
      7 => g.copyWith(
        lens: g.lens.copyWith(distortionEnabled: !g.lens.distortionEnabled, distortionK1: r(-0.1, 0.1)),
      ),
      8 => g.copyWith(
        lens: g.lens.copyWith(enabled: !g.lens.enabled, caRed: r(0.999, 1.001), caBlue: r(0.999, 1.001)),
      ),
      _ => g.copyWith(
        lens: g.lens.copyWith(vignettingEnabled: !g.lens.vignettingEnabled, vignettingK1: r(-0.4, 0.4)),
      ),
    };
    commit('geometry', doc.copyWith(geometry: next));
  }

  void undoRedo() {
    if (history.length < 2) return;
    // Mostly one step, occasionally a jump to any document.
    final to = switch (rnd.nextInt(4)) {
      0 => rnd.nextInt(history.length),
      1 => math.min(history.length - 1, at + 1),
      _ => math.max(0, at - 1 - rnd.nextInt(2)),
    };
    log.add('undo / redo → $to');
    at = to;
    doc = history[at];
  }

  void view() {
    if (rnd.nextBool()) {
      lod = rnd.nextInt(3);
      log.add('zoom → LOD $lod');
    } else {
      vx += rnd.nextInt(3) - 1;
      vy += rnd.nextInt(3) - 1;
      log.add('pan');
    }
  }

  void step() {
    if (strokeEditsLeft > 0) return editSameStroke();
    final n = rnd.nextInt(100);
    if (n < 16) {
      develop();
    } else if (n < 22) {
      detail();
    } else if (n < 44) {
      brush();
    } else if (n < 58) {
      local();
    } else if (n < 72) {
      retouch();
    } else if (n < 80) {
      geometry();
    } else if (n < 90) {
      undoRedo();
    } else {
      view();
    }
  }

  /// Visible tiles: the 3×2 block of the layer that starts at (vx, vy).
  List<TileId> visible() {
    final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, lod);
    final all = layer.tiles;
    if (all.length <= 6) return all;
    final nx = all.map((t) => t.ix).reduce(math.max) + 1, ny = all.map((t) => t.iy).reduce(math.max) + 1;
    vx = vx.clamp(0, math.max(0, nx - 3));
    vy = vy.clamp(0, math.max(0, ny - 2));
    return [
      for (final t in all)
        if (t.ix >= vx && t.ix < vx + 3 && t.iy >= vy && t.iy < vy + 2) t,
    ];
  }
}
