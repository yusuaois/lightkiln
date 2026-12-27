// Synthetic documents with a fixed random seed, in v1 form (AdjustmentParams).
//
// N brush strokes, each a random walk of 50–400 points with a radius of 10–150 source pixels, 20%
// of them erasing, are distributed in turn to the brush masks of 3 local adjustments. A retouch
// layer has 100 clone strokes (spot_removal marks along the path at 0.15 × radius, as in the app;
// the marks of a stroke share createdAt).
//
// Uses only integer / double arithmetic and its own random numbers, so the documents are the same
// on every platform.
import 'dart:math' as math;
import 'dart:ui' show Offset;

import 'package:lightkiln/brushes/clone_stamp/clone_stamp_model.dart';
import 'package:lightkiln/core/document/document.dart' as v2;
import 'package:lightkiln/core/geometry/vec.dart' show Vec2;
import 'package:lightkiln/core/models/adjustment_params.dart';
import 'package:lightkiln/core/models/local_adjustment.dart';
import 'package:lightkiln/core/models/local_params.dart';
import 'package:lightkiln/core/models/mask_shape.dart';

/// xorshift32 generator, independent of `Random` in dart:math, whose implementation may change with
/// the SDK.
class SyntheticRng {
  int _s;
  SyntheticRng(int seed) : _s = seed == 0 ? 0x9e3779b9 : seed & 0xffffffff;
  int nextU32() {
    var x = _s;
    x ^= (x << 13) & 0xffffffff;
    x ^= x >> 17;
    x ^= (x << 5) & 0xffffffff;
    return _s = x & 0xffffffff;
  }

  double next() => nextU32() / 4294967296.0;
  double range(double a, double b) => a + (b - a) * next();
  int intRange(int a, int b) => a + (nextU32() % (b - a + 1));

  /// Approximately normal (sum of 12 uniform numbers).
  double gauss() {
    var s = 0.0;
    for (var i = 0; i < 12; i++) {
      s += next();
    }
    return s - 6;
  }
}

/// Random walk of [n] points in source pixels, with a step proportional to the radius, bouncing off
/// the edges.
List<Offset> _walk(SyntheticRng r, int n, double radius, int w, int h) {
  var x = r.range(0.05, 0.95) * w, y = r.range(0.05, 0.95) * h;
  var theta = r.range(0, 2 * math.pi);
  final pts = <Offset>[Offset(x, y)];
  for (var i = 1; i < n; i++) {
    theta += r.gauss() * 0.35;
    final step = r.range(0.15, 0.5) * radius;
    x += math.cos(theta) * step;
    y += math.sin(theta) * step;
    if (x < 0 || x > w) {
      theta = math.pi - theta;
      x = x.clamp(0, w.toDouble());
    }
    if (y < 0 || y > h) {
      theta = -theta;
      y = y.clamp(0, h.toDouble());
    }
    pts.add(Offset(x, y));
  }
  return pts;
}

/// Synthetic document with [strokes] brush strokes for a source of [srcW]×[srcH]. The geometry is
/// identity, so normalized output equals normalized source.
AdjustmentParams syntheticDocument({
  required int strokes,
  required int srcW,
  required int srcH,
  int cloneStrokes = 100,
  int seed = 20261101,
}) {
  final r = SyntheticRng(seed);
  final perLocal = List.generate(3, (_) => <BrushStroke>[]);
  for (var i = 0; i < strokes; i++) {
    final radius = r.range(10, 150);
    final pts = _walk(r, r.intRange(50, 400), radius, srcW, srcH);
    perLocal[i % 3].add(
      BrushStroke(
        points: [for (final p in pts) Offset(p.dx / srcW, p.dy / srcH)],
        radius: radius / srcW,
        hardness: r.range(0.3, 1.0),
        flow: r.range(0.5, 1.0),
        erase: r.next() < 0.2,
      ),
    );
  }
  const localParams = [
    LocalParams(exposure: 0.5),
    LocalParams(exposure: -0.5),
    LocalParams(saturation: 30),
  ];
  final locals = [
    for (var i = 0; i < 3; i++)
      LocalAdjustment(
        id: 'l_perf_$i',
        name: 'perf $i',
        mask: BrushMask(strokes: perLocal[i]),
        params: localParams[i],
      ),
  ];

  final marks = <SpotMark>[];
  final t0 = DateTime.utc(2026, 11, 1, 12);
  for (var i = 0; i < cloneStrokes; i++) {
    final radius = r.range(10, 60);
    final path = _walk(r, r.intRange(20, 80), radius, srcW, srcH);
    final off = Offset(r.range(-800, 800), r.range(-800, 800));
    final createdAt = t0.add(Duration(seconds: i));
    // Marks along the path at 0.15 × radius, like PathBrushTracker of StampGestureHandler.
    final spacing = radius * 0.15;
    var carry = 0.0;
    void add(Offset t) {
      final s = Offset(
        (t.dx + off.dx).clamp(0, srcW.toDouble()),
        (t.dy + off.dy).clamp(0, srcH.toDouble()),
      );
      marks.add(
        SpotMark(
          source: Offset(s.dx / srcW, s.dy / srcH),
          target: Offset(t.dx / srcW, t.dy / srcH),
          radius: radius / srcW,
          hardness: 0.8,
          createdAt: createdAt,
        ),
      );
    }

    add(path.first);
    for (var k = 1; k < path.length; k++) {
      final a = path[k - 1], b = path[k];
      final seg = (b - a).distance;
      var t = spacing - carry;
      while (t <= seg) {
        add(Offset.lerp(a, b, t / seg)!);
        t += spacing;
      }
      carry = seg - (t - spacing);
    }
  }

  return AdjustmentParams(
    locals: locals,
    brushMarks: cloneStrokes == 0 ? const {} : {'spot_removal': marks},
  );
}

/// Document closer to real use (label `r<N>`, such as `r150`), in contrast to the long random walks
/// of [syntheticDocument].
///
/// Has 3 local adjustments with a brush of [perLocalMin]–[perLocalMax] strokes each (N limits the
/// total: each takes the smaller of N / 3 and a random number in that range). Each stroke is a
/// smooth curve of 5–15% of the image width with points at 0.25 × radius and a radius of 15–100
/// source pixels; 10% are erasing. Also [cloneStrokes] clone strokes.
AdjustmentParams realisticDocument({
  required int strokes,
  required int srcW,
  required int srcH,
  int perLocalMin = 30,
  int perLocalMax = 60,
  int cloneStrokes = 20,
  int seed = 20261130,
}) {
  final r = SyntheticRng(seed);
  final perLocal = List.generate(3, (_) => <BrushStroke>[]);
  for (var l = 0; l < 3; l++) {
    final count = math.min((strokes / 3).ceil(), r.intRange(perLocalMin, perLocalMax));
    // The strokes of a local adjustment lie in one area of the image, as in real retouching (sky,
    // face, foreground).
    final cx = r.range(0.2, 0.8) * srcW, cy = r.range(0.2, 0.8) * srcH;
    for (var i = 0; i < count; i++) {
      final radius = r.range(15, 100);
      final length = r.range(0.05, 0.15) * srcW;
      final spacing = radius * 0.25;
      final pts = math.max(3, (length / spacing).round());
      var x = (cx + r.gauss() * 0.08 * srcW).clamp(0, srcW.toDouble());
      var y = (cy + r.gauss() * 0.08 * srcH).clamp(0, srcH.toDouble());
      var theta = r.range(0, 2 * math.pi);
      final path = <Offset>[Offset(x.toDouble(), y.toDouble())];
      for (var k = 1; k < pts; k++) {
        theta += r.gauss() * 0.08;
        x = (x + math.cos(theta) * spacing).clamp(0, srcW.toDouble());
        y = (y + math.sin(theta) * spacing).clamp(0, srcH.toDouble());
        path.add(Offset(x.toDouble(), y.toDouble()));
      }
      perLocal[l].add(
        BrushStroke(
          points: [for (final p in path) Offset(p.dx / srcW, p.dy / srcH)],
          radius: radius / srcW,
          hardness: r.range(0.3, 1.0),
          flow: r.range(0.5, 1.0),
          erase: r.next() < 0.1,
        ),
      );
    }
  }
  final base = syntheticDocument(strokes: 0, cloneStrokes: cloneStrokes, srcW: srcW, srcH: srcH, seed: seed);
  return AdjustmentParams(
    locals: [
      for (var i = 0; i < 3; i++)
        LocalAdjustment(
          id: base.locals[i].id,
          name: base.locals[i].name,
          mask: BrushMask(strokes: perLocal[i]),
          params: base.locals[i].params,
        ),
    ],
    brushMarks: base.brushMarks,
  );
}

/// A new stroke for scenarios 3 / 6 along a path in source pixels.
BrushStroke syntheticStroke(List<Offset> srcPx, int srcW, int srcH, {double radiusPx = 60}) =>
    BrushStroke(
      points: [for (final p in srcPx) Offset(p.dx / srcW, p.dy / srcH)],
      radius: radiusPx / srcW,
    );

// ---- Snapshots (on the migrated v2 document) ----

/// Three kinds of history snapshots of the synthetic document, all with the same sharpen:
/// - a: only develop differs (exposure −0.5; same retouch, denoise and local adjustments).
/// - b: develop and denoise differ (a + denoise 30 / 20).
/// - c: only strokes differ (without the last 10 % of every brush component and the last 10 retouch
///   strokes; same develop).
enum SyntheticSnapshotKind { a, b, c }

/// Repetition [rep] (from 0) of [kind], derived from the migrated v2 document [doc].
///
/// Each repetition changes exposure by another 0.01, denoise of b by 1, and removes 1 more stroke
/// for c, so that neither results nor intermediate results of the snapshot (denoised regions,
/// coverage, patches) hit another repetition by content.
v2.HistorySnapshot syntheticSnapshot(v2.EditDocument doc, SyntheticSnapshotKind kind, int rep) {
  final d = doc.develop;
  var develop = d.copyWith(exposure: d.exposure + 0.01 * rep + (kind == SyntheticSnapshotKind.c ? 0 : -0.5));
  if (kind == SyntheticSnapshotKind.b) develop = develop.copyWith(denoiseLuma: 30.0 + rep, denoiseColor: 20.0 + rep);
  var retouch = doc.retouch;
  var locals = doc.locals;
  if (kind == SyntheticSnapshotKind.c) {
    retouch = _dropLastRetouch(doc.retouch, 10 + rep);
    locals = [
      for (final l in doc.locals)
        l.isPlaceholder
            ? l
            : l.copyWith(
                components: [
                  for (final c in l.components)
                    if (c is v2.BrushComponent && c.strokes.isNotEmpty)
                      c.copyWith(
                        strokes: c.strokes.sublist(0, math.max(0, c.strokes.length - (c.strokes.length + 9) ~/ 10 - rep)),
                      )
                    else
                      c,
                ],
              ),
    ];
  }
  return v2.HistorySnapshot(
    label: 'perf ${kind.name}$rep',
    at: DateTime.utc(2026, 12, 1).add(Duration(minutes: kind.index * 100 + rep)),
    fromRevision: doc.revision,
    develop: develop,
    retouch: retouch,
    locals: locals,
  );
}

/// Removes the last [k] strokes, in document order, from the retouch layers.
v2.RetouchStack _dropLastRetouch(v2.RetouchStack s, int k) {
  final layers = [...s.layers];
  for (var i = layers.length - 1; i >= 0 && k > 0; i--) {
    final l = layers[i];
    if (l.unparsed != null || l.strokes.isEmpty) continue;
    final drop = math.min(k, l.strokes.length);
    layers[i] = l.copyWith(strokes: l.strokes.sublist(0, l.strokes.length - drop));
    k -= drop;
  }
  return v2.RetouchStack(layers: layers, extras: s.extras);
}

/// Stand-in for the child document of a snapshot: develop (without sharpen), retouch layers and
/// local adjustments of the snapshot with the source and geometry of [doc].
///
/// [tag] is appended to the ids of brush components, so that coverage is organized separately from
/// the current document. The identity of a component is not a part of the content key, so equal
/// strokes are still shared.
v2.EditDocument snapshotSubDocument(v2.EditDocument doc, v2.HistorySnapshot snap, String tag) => v2.EditDocument(
  source: doc.source,
  develop: snap.develop.copyWith(sharpenAmount: 0),
  geometry: doc.geometry,
  retouch: snap.retouch,
  locals: [
    for (final l in snap.locals)
      l.isPlaceholder
          ? l
          : l.copyWith(
              components: [
                for (final c in l.components)
                  if (c is v2.BrushComponent)
                    v2.BrushComponent(
                      id: v2.NodeId('${c.id.value}@$tag'),
                      op: c.op,
                      enabled: c.enabled,
                      opacity: c.opacity,
                      strokes: c.strokes,
                      refine: c.refine,
                    )
                  else
                    c,
              ],
            ),
  ],
);

// ---- A real history restore in the document (on the migrated v2 document) ----

/// Mask of a local adjustment: with [cover] = 1 the whole image (a linear gradient that starts and
/// ends left of the image, so it is 1 everywhere), otherwise a circle in the center whose area
/// above 0 is [cover] of the image (feather 0.2).
List<v2.MaskComponent> restoreMask(v2.EditDocument doc, double cover, String tag) {
  final w = doc.source.width.toDouble(), h = doc.source.height.toDouble();
  if (cover >= 1) {
    return [v2.LinearGradientComponent(id: v2.NodeId('c_full_$tag'), start: Vec2(-2 * w, 0), end: Vec2(-w, 0))];
  }
  final r = math.sqrt(cover * w * h / math.pi);
  return [
    v2.RadialGradientComponent(id: v2.NodeId('c_circle_$tag'), center: Vec2(w / 2, h / 2), rx: r, ry: r, feather: 0.2),
  ];
}

/// Adds a history restore of [snap] to the end of the local adjustments of [doc], storing the
/// snapshot in the document with id [snapId]. See [restoreMask] for the mask.
v2.EditDocument withHistoryRestore(v2.EditDocument doc, v2.HistorySnapshot snap, String snapId, {double cover = 1}) {
  final id = v2.NodeId(snapId);
  return doc.copyWith(
    locals: [
      ...doc.locals,
      v2.LocalAdjustment(
        id: v2.NodeId('l_$snapId'),
        components: restoreMask(doc, cover, snapId),
        effect: v2.HistoryRestoreEffect(id),
      ),
    ],
    snapshots: {...doc.snapshots, id: snap},
  );
}

/// For comparison: adds a parametric local adjustment (exposure [exposure]) with the same mask to
/// the end of the local adjustments of [doc].
v2.EditDocument withExposureLocal(v2.EditDocument doc, double exposure, String tag, {double cover = 1}) => doc.copyWith(
  locals: [
    ...doc.locals,
    v2.LocalAdjustment(
      id: v2.NodeId('l_exp_$tag'),
      components: restoreMask(doc, cover, tag),
      effect: v2.ParamsEffect(v2.LocalParamValues({'exposure': exposure})),
    ),
  ],
);
