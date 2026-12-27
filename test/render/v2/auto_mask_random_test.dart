// Random test of Auto Mask (brushes with a color gate), heavier than the gated seeds of
// render_cache_random_test.
//
// The source is 1056×384. Its long side is over 1024, so reference colors come from level 1 and not
// from the full-size canonical layer, and the strip keeps whole-image comparisons cheap. The
// document starts with 60 strokes in three brush components, two of them gated, with erasing
// strokes among them. Each step does one of these at random:
// - Auto Mask on or off, another tolerance (0, 0.01 and 1 included), or a stroke added, deleted,
//   changed or inserted in a gated component.
// - A live stroke into a brush component, or a clone stroke, which shows only a trace where it
//   meets gated strokes. Three timings. One in four starts outside the photo with large spacing and
//   a large tip. Sometimes several in a row, without waiting for the coverage of the previous one
//   to be stored. Committed or canceled at random.
// - A step of `RandomEditSession`: develop, denoise, retouch, geometry, undo / redo, zoom, pan.
//
// After every step, cached tiles match cold ones; one step in five requests them as during a drag.
// Every few steps, tiles match the whole image, the cached whole image and the cached mask view
// match cold ones, and tiled export matches the preview. After a live stroke, what each target
// showed last matches a cold render of the committed document.
//
// The cold side **always uses new objects** ([_fresh]). Reference colors, retouch plans and key
// calculators are memoized on strokes, layers and documents. With shared objects, a key that lacks
// an input would give both sides the same outdated value.
//
// Seeds are fixed; a failure prints seed, step and edits. Even seeds have a cache of only 900 KB,
// which evicts all the time. AUTO_MASK_STEPS sets the steps (default 16) of the two seeds.
// AUTO_MASK_SEEDS adds seeds, separated by commas. AUTO_MASK_HISTORY_SEEDS adds seeds whose
// document starts with a history restore with gated brushes in the snapshot (slow, none by
// default).
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/retouch_tools.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/raster/stroke_gate.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/live_strokes.dart';
import '../../helpers/random_session.dart';
import '../../helpers/render_helpers.dart';

const int _w = 1056, _h = 384;
const int _steps = int.fromEnvironment('AUTO_MASK_STEPS', defaultValue: 16);
const String _moreSeeds = String.fromEnvironment('AUTO_MASK_SEEDS');
const String _historySeeds = String.fromEnvironment('AUTO_MASK_HISTORY_SEEDS');

List<int> _seedsOf(String list) => [for (final s in list.split(',')) ?int.tryParse(s.trim())];

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

int _differing(Uint8List a, Uint8List b) {
  var n = a.length == b.length ? 0 : 1;
  for (var k = 0; k < math.min(a.length, b.length); k++) {
    if (a[k] != b[k]) n++;
  }
  return n;
}

/// Returns the same document built from new objects: strokes, retouch layers, local adjustments and
/// the document itself.
EditDocument _fresh(EditDocument d) {
  final f = d.retarget(d.source);
  expect(f, d, reason: 'still the same document with new objects');
  return f;
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, sensorNoise: 3);
    source = CanonicalSource(image, sourceOf(_w, _h));
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 96;
  });
  tearDownAll(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    image.dispose();
  });

  test('the source is large enough: reference colors come from a level coarser than full size', () {
    expect(autoMaskRefLevel(_w, _h), 1);
  });

  test('denoise and retouch change the reference colors: the cached mask with the same stroke objects matches a cold one with new objects', () async {
    final strokes = [
      strokeOf('s_1', const [Vec2(300, 120), Vec2(520, 180), Vec2(700, 150)], radius: 22, hardness: 0.6),
      strokeOf('s_2', const [Vec2(420, 240), Vec2(610, 290)], radius: 30, hardness: 0.3, flow: 0.5),
    ];
    const local = NodeId('l_a');
    RetouchStack clone(double opacity) => RetouchStack(
      layers: [
        RetouchLayer(
          id: const NodeId('r_1'),
          opacity: opacity,
          strokes: [
            RetouchStroke(
              stroke: strokeOf('s_c', const [Vec2(290, 120), Vec2(540, 185)], radius: 18),
              toolId: 'clone',
              toolVersion: 1,
              data: const OffsetToolData(Vec2(160, 90)),
            ),
          ],
        ),
      ],
    );
    // The brush component and its strokes stay the same objects. Only the rest of the document
    // changes.
    final brush = localOf(
      local.value,
      [BrushComponent(id: const NodeId('c_a'), strokes: strokes, refine: const EdgeRefine(tolerance: 0.06))],
      {'exposure': 1.0},
    );
    EditDocument docOf({DevelopParams develop = const DevelopParams(), RetouchStack retouch = const RetouchStack()}) =>
        EditDocument(source: sourceOf(_w, _h), develop: develop, retouch: retouch, locals: [brush]);
    final cache = TileCache();
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache), plain = DocRenderExecutor(shaders);
    Future<Uint8List> mask(DocRenderExecutor e, EditDocument d) async {
      final r = await e.render(
        DocRenderRequest(document: d, purpose: DocPurpose.maskView, source: source, outputLod: 0, maskLocal: local),
      );
      try {
        return await _pixels(r.image);
      } finally {
        r.dispose();
      }
    }

    Uint8List? last;
    for (final (name, d) in [
      ('start', docOf()),
      ('denoise', docOf(develop: const DevelopParams(denoiseLuma: 60, denoiseColor: 80))),
      ('no denoise, clone at the points of the strokes', docOf(retouch: clone(1))),
      ('retouch layer opacity 0.4', docOf(retouch: clone(0.4))),
      ('back to the start', docOf()),
    ]) {
      final a = await mask(ex, d);
      final b = await mask(plain, _fresh(d));
      expect(_differing(a, b), 0, reason: name);
      // The step must change the mask, otherwise the comparison above proves nothing.
      if (last != null) expect(_differing(a, last), greaterThan(0), reason: '$name: the mask should change too');
      last = a;
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  Future<void> session(int seed, {bool history = false}) async {
    final boot = math.Random(seed * 7919);
    double r(double a, double b) => a + (b - a) * boot.nextDouble();
    // Within an area of 400×300 so that they overlap, with erasing strokes among them.
    Stroke many(int i, double ox, double oy) {
      var p = Vec2(ox + r(0, 400), oy + r(0, 300));
      final pts = <Vec2>[p];
      for (var k = 0, n = boot.nextInt(40); k < n; k++) {
        p = Vec2((p.x + r(-18, 18)).clamp(-20, _w + 20.0), (p.y + r(-18, 18)).clamp(-20, _h + 20.0));
        pts.add(p);
      }
      return strokeOf(
        'm${seed}_$i',
        pts,
        radius: r(2, 26),
        hardness: boot.nextDouble(),
        flow: boot.nextBool() ? 1 : r(0.15, 0.9),
        opacity: boot.nextInt(4) == 0 ? r(0.3, 0.9) : 1,
        mode: boot.nextInt(5) == 0 ? StrokeMode.erase : StrokeMode.paint,
      );
    }

    final ox = r(0, _w - 420), oy = r(0, _h - 320);
    final plainStart = EditDocument(
      source: sourceOf(_w, _h),
      develop: const DevelopParams(exposure: 0.2, contrast: 10),
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_main'),
            strokes: [
              RetouchStroke(
                stroke: strokeOf('s_c0', [Vec2(ox + 120, oy + 90), Vec2(ox + 170, oy + 120)], radius: 14),
                toolId: 'clone',
                toolVersion: 1,
                data: const OffsetToolData(Vec2(90, 40)),
              ),
            ],
          ),
        ],
      ),
      locals: [
        localOf(
          'l_a',
          [
            BrushComponent(
              id: const NodeId('c_a'),
              strokes: [for (var i = 0; i < 36; i++) many(i, ox, oy)],
              refine: const EdgeRefine(tolerance: 0.2),
            ),
            BrushComponent(
              id: const NodeId('c_b'),
              op: MaskOp.subtract,
              strokes: [for (var i = 36; i < 44; i++) many(i, ox, oy)],
            ),
          ],
          {'exposure': 1.0, 'saturation': -40},
        ),
        localOf(
          'l_b',
          [
            BrushComponent(
              id: const NodeId('c_c'),
              strokes: [for (var i = 44; i < 60; i++) many(i, ox + 60, oy + 40)],
              refine: const EdgeRefine(tolerance: 0.08),
            ),
          ],
          {'exposure': -0.8},
        ),
      ],
    );

    // A history restore with gated brushes in the snapshot, whose retouch layers and denoise differ
    // from the current document.
    EditDocument historyStart() {
      final d = withAutoMask(historyRestoreDocs(_w, _h)[seed % 3 == 0 ? 'nested' : 'restore']!);
      return d.copyWith(
        locals: [...d.locals, ...plainStart.locals],
        snapshots: {
          for (final e in d.snapshots.entries)
            e.key: switch (e.value) {
              final HistorySnapshot h => HistorySnapshot(
                label: h.label,
                at: h.at,
                fromRevision: h.fromRevision,
                develop: h.develop,
                retouch: h.retouch,
                locals: withAutoMask(EditDocument(source: d.source, locals: h.locals), tolerance: 0.12).locals,
              ),
              final other => other,
            },
        },
      );
    }

    final s = RandomEditSession(seed, history ? historyStart() : plainStart, w: _w, h: _h);
    final cache = TileCache(budgetBytes: seed.isEven ? 900 << 10 : 256 << 20, availableMemory: () => null);
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache);
    final plain = DocRenderExecutor(shaders);

    String where(int i) =>
        'seed $seed, step $i (${s.log.isEmpty ? 'start' : s.log.last})\n'
        'last edits: ${s.log.skip(math.max(0, s.log.length - 14)).join(' → ')}';

    List<({NodeId local, BrushComponent comp})> brushes() => [
      for (final l in s.editableLocals)
        for (final c in l.components)
          if (c is BrushComponent) (local: l.id, comp: c),
    ];

    /// Switches Auto Mask on or off, or changes the tolerance.
    void autoMask() {
      final all = brushes();
      if (all.isEmpty) return s.brush();
      final at = s.pick(all);
      final c = at.comp;
      final EdgeRefine? next = switch (s.rnd.nextInt(5)) {
        0 => c.refine == null ? EdgeRefine(tolerance: s.r(0.02, 0.5)) : null,
        1 => EdgeRefine(tolerance: s.pick([0.0, 0.01, 0.15, 1.0])),
        _ => EdgeRefine(tolerance: s.r(0.01, 0.6), edgeStrength: s.r(0, 1)),
      };
      s.commit(
        'auto mask ${c.id.value}: ${next == null ? 'off' : next.tolerance.toStringAsFixed(3)}',
        s.doc.updateLocal(at.local, (l) => l.updateComponent(c.id, (c) => (c as BrushComponent).withRefine(next))),
      );
    }

    /// Adds, deletes, changes or inserts strokes in a gated component.
    void gatedBrush() {
      final gated = [
        for (final b in brushes())
          if (b.comp.refine != null) b,
      ];
      if (gated.isEmpty) return autoMask();
      final at = s.pick(gated);
      final strokes = [...at.comp.strokes];
      final what = s.rnd.nextInt(6);
      if (what <= 2 || strokes.isEmpty) {
        for (var n = 1 + s.rnd.nextInt(3); n > 0; n--) {
          strokes.add(s.stroke());
        }
      } else if (what == 3) {
        strokes.removeAt(s.rnd.nextInt(strokes.length));
      } else if (what == 4) {
        final i = s.rnd.nextInt(strokes.length);
        strokes[i] = strokes[i].copyWith(radius: s.r(3, 30), hardness: s.rnd.nextDouble());
      } else {
        strokes.insert(s.rnd.nextInt(strokes.length + 1), s.stroke());
      }
      s.commit(
        'gated brush $what',
        s.doc.updateLocal(
          at.local,
          (l) => l.updateComponent(at.comp.id, (c) => (c as BrushComponent).copyWith(strokes: strokes)),
        ),
      );
    }

    DocRenderRequest req(EditDocument d, {bool transient = false}) => DocRenderRequest(
      document: d,
      purpose: DocPurpose.viewport,
      source: source,
      outputLod: s.lod,
      transient: transient,
    );

    Future<Map<TileId, Uint8List>> tiles(
      DocRenderExecutor e,
      EditDocument d,
      List<TileId> ids, {
      bool transient = false,
    }) async {
      final images = <TileId, ui.Image>{};
      await e.renderTiles(req(d, transient: transient), ids, (id, img) => images[id] = img);
      final out = <TileId, Uint8List>{};
      for (final en in images.entries) {
        out[en.key] = await _pixels(en.value);
        en.value.dispose();
      }
      return out;
    }

    Future<void> whole(int i, DocPurpose purpose, {NodeId? mask, int lod = 1}) async {
      DocRenderRequest rq(EditDocument d) =>
          DocRenderRequest(document: d, purpose: purpose, source: source, outputLod: lod, maskLocal: mask);
      final a = await ex.render(rq(s.doc));
      final b = await plain.render(rq(_fresh(s.doc)));
      try {
        final n = _differing(await _pixels(a.image), await _pixels(b.image));
        expect(n, 0, reason: '${purpose.name} whole image (LOD $lod): cached and cold differ in $n bytes: ${where(i)}');
      } finally {
        a.dispose();
        b.dispose();
      }
    }

    /// Cold visible tiles match the same part of the whole image.
    Future<void> tileVsWhole(int i, Map<TileId, Uint8List> cold, List<TileId> ids) async {
      final layer = DocRenderExecutor.outputLayer(s.doc, DocPurpose.viewport, s.lod);
      if (layer.isSingle) return;
      final rr = await plain.render(req(_fresh(s.doc)));
      try {
        final wb = await _pixels(rr.image), ww = rr.image.width;
        for (final id in ids) {
          final rect = layer.rectOf(id), tb = cold[id]!;
          for (var y = 0; y < rect.height; y++) {
            for (var x = 0; x < rect.width; x++) {
              final a = ((rect.top + y) * ww + rect.left + x) * 4, b = (y * rect.width + x) * 4;
              if (wb[a] != tb[b] || wb[a + 1] != tb[b + 1] || wb[a + 2] != tb[b + 2] || wb[a + 3] != tb[b + 3]) {
                fail(
                  'tile $id (LOD ${s.lod}) differs from the whole image at (${rect.left + x}, ${rect.top + y}) of the layer: '
                  '${wb.sublist(a, a + 4)} / ${tb.sublist(b, b + 4)}: ${where(i)}',
                );
              }
            }
          }
        }
      } finally {
        rr.dispose();
      }
    }

    /// Tiled export matches the whole-image preview.
    Future<void> exportVsPreview(int i) async {
      final lod = s.rnd.nextInt(2);
      // Export first searches source points for spot heals without one, so the preview uses the
      // document with the same results.
      final resolved = (await plain.resolvePendingSpotHeals(s.doc, source)).document;
      final want = await plain.render(
        DocRenderRequest(document: _fresh(resolved), purpose: DocPurpose.viewport, source: source, outputLod: lod),
      );
      Exporter.debugBlockEdge = 200 >> lod;
      try {
        final out = await Exporter.renderPixels(shaders: shaders, document: s.doc, source: source, debugOutputLod: lod);
        try {
          final n = _differing(await _pixels(want.image), out.pixels.bytes);
          expect(n, 0, reason: 'export (LOD $lod) and preview differ in $n bytes: ${where(i)}');
        } finally {
          out.pixels.dispose();
        }
      } finally {
        Exporter.debugBlockEdge = null;
        want.dispose();
      }
    }

    // Coverage stores that were not awaited.
    final stores = <Future<void>>[];

    /// Paints a live stroke into a brush component, or a clone stroke. Returns false when no
    /// session can be opened.
    Future<bool> liveStroke(int i) async {
      final all = brushes();
      final clone = s.rnd.nextInt(3) == 0;
      if (!clone && all.isEmpty) return false;
      final at = clone ? null : s.pick(all);
      final p = clone ? placeClone(Vec2(s.r(-120, 120), s.r(-80, 80))) : placeInto(at!.local, at.comp.id);
      final ids = s.visible();
      final layer = DocRenderExecutor.outputLayer(s.doc, DocPurpose.viewport, s.lod);
      final rq = req(s.doc);
      final images = <TileId, ui.Image>{};
      final give = s.rnd.nextInt(3);
      if (give < 2) await ex.renderTiles(rq, ids, (id, img) => images[id] = img);
      final LiveSession live;
      try {
        live = await ex.beginLive(
          rq,
          apply: p.apply,
          targets: [
            for (final id in ids) LiveTarget(layer.rectOf(id), image: give == 0 || id.ix.isEven ? images[id] : null),
          ],
        );
      } on UnsupportedError {
        s.log.add('live stroke: no session');
        return false;
      } finally {
        for (final img in images.values) {
          img.dispose();
        }
      }
      // Timing: 0 waits for the coverage in every frame, 1 prepares it before pointer down, 2 shows
      // the trace first and updates when the coverage is ready.
      final mode = s.rnd.nextInt(3);
      LiveSession.debugWaitForCoverage = mode == 0;
      if (mode == 1) await live.prepareAhead();
      final points = 3 + s.rnd.nextInt(90);
      final vis = ids.map(layer.rectOf).reduce((a, b) => a.expandToInclude(b));
      final scale = (1 << s.lod).toDouble();
      final center =
          s.doc.chain.toCanonical(
            Vec2(
              (vis.left + vis.width * s.rnd.nextDouble()) * scale,
              (vis.top + vis.height * s.rnd.nextDouble()) * scale,
            ),
          ) ??
          const Vec2(_w / 2, _h / 2);
      // One in four starts outside the photo with large spacing and a large tip, which makes the
      // guide image grow.
      final wild = s.rnd.nextInt(4) == 0;
      final from = !wild
          ? Vec2(center.x.clamp(8, _w - 8.0), center.y.clamp(8, _h - 8.0))
          : switch (s.rnd.nextInt(4)) {
              0 => Vec2(-s.r(5, 140), center.y),
              1 => Vec2(_w + s.r(5, 140), center.y),
              2 => Vec2(center.x, -s.r(5, 140)),
              _ => Vec2(center.x, _h + s.r(5, 140)),
            };
      final margin = wild ? 160.0 : 12.0;
      final stroke = walkStroke(
        s.rnd.nextInt(1 << 30),
        from,
        within: ui.Rect.fromLTRB(-margin, -margin, _w + margin, _h + margin),
        id: s.id('s'),
        points: points,
        step: (wild ? s.r(6, 40) : s.r(2, 9)) * scale,
        radius: (wild ? s.r(2, 70) : s.r(3, 24)) * scale,
        hardness: s.rnd.nextDouble(),
        flow: s.rnd.nextBool() ? 1 : s.r(0.2, 0.9),
        opacity: s.rnd.nextInt(4) == 0 ? s.r(0.3, 0.9) : 1,
        mode: !clone && s.rnd.nextInt(5) == 0 ? StrokeMode.erase : StrokeMode.paint,
      );
      final shown = <TileRect, Uint8List>{};
      var touched = false;
      try {
        for (var n = 0; n < points;) {
          n = math.min(points, n + 1 + s.rnd.nextInt(15));
          final pre = strokePrefix(stroke, n);
          var o = await live.update(pre);
          if (o != null && o.pending) {
            await live.prepare(pre);
            o = await live.update(pre);
          }
          if (o == null) continue;
          for (final e in o.images.entries) {
            shown[e.key] = await _pixels(e.value);
          }
          o.dispose();
        }
      } on LiveGateTouched {
        touched = true;
      } finally {
        LiveSession.debugWaitForCoverage = false;
      }
      final fin = strokeCommitted(stroke);
      final next = p.apply(s.doc, fin);
      if (touched) {
        live.cancel();
        s.commit('live clone stroke meets gated strokes: trace only', next);
        return true;
      }
      if (s.rnd.nextInt(5) == 0) {
        live.cancel();
        s.log.add('live stroke: cancelled');
        return true;
      }
      final LivePromotion promo;
      try {
        promo = await live.commit(fin);
      } on LiveGateTouched {
        s.commit('live clone stroke meets gated strokes on release', next);
        return true;
      }
      for (final f in promo.finals.entries) {
        shown[f.key] = await _pixels(f.value.image);
      }
      // Half of the time the next step starts before the coverage is stored, as with quick strokes.
      if (s.rnd.nextBool()) {
        await promo.coverageStored;
      } else {
        stores.add(promo.coverageStored);
      }
      final promoted = promo.promoted;
      promo.dispose();
      final target = clone ? 'clone' : 'stroke (${at!.comp.id.value}${at.comp.refine == null ? '' : ', gated'})';
      s.commit('live $target ($points points, timing $mode${wild ? ', from outside' : ''})', next);
      if (!promoted) return true;
      final cold = await tiles(plain, _fresh(s.doc), ids);
      for (final id in ids) {
        final have = shown[layer.rectOf(id)];
        if (have == null) continue;
        final n = _differing(have, cold[id]!);
        if (n > 0) fail('live stroke: tile $id last showed $n bytes that differ from a cold render of the committed document: ${where(i)}');
      }
      return true;
    }

    for (var i = 0; i <= _steps; i++) {
      if (i > 0) {
        final n = s.rnd.nextInt(100);
        if (n < 16) {
          if (!await liveStroke(i)) {
            s.step();
          } else if (s.rnd.nextInt(3) == 0) {
            // Several strokes in a row.
            for (var k = 1 + s.rnd.nextInt(5); k > 0; k--) {
              await liveStroke(i);
            }
          }
        } else if (n < 30) {
          autoMask();
        } else if (n < 44) {
          gatedBrush();
        } else {
          s.step();
        }
      }
      final ids = s.visible();
      final dragging = s.rnd.nextInt(5) == 0;
      final a = await tiles(ex, s.doc, ids, transient: dragging);
      final b = await tiles(plain, _fresh(s.doc), ids, transient: dragging);
      expect(a.keys.toSet(), ids.toSet(), reason: where(i));
      for (final id in ids) {
        final n = _differing(a[id]!, b[id]!);
        if (n > 0) {
          fail('tile $id (LOD ${s.lod}${dragging ? ', during a drag' : ''}): cached and cold differ in $n bytes: ${where(i)}');
        }
      }
      // Whole-image comparisons are slow, so each kind runs every few steps, at different ones.
      if (i % 6 == 3 && !dragging) await tileVsWhole(i, b, ids);
      if (i % 10 == 5) await whole(i, DocPurpose.viewport, lod: 1 + s.rnd.nextInt(2));
      if (i % 24 == 12) await exportVsPreview(i);
      if (i % 12 == 8) {
        final shownMasks = [
          for (final l in s.editableLocals)
            if (DocGraphBuilder.build(s.doc, maskLocal: l.id).maskEnd.containsKey(l.id)) l.id,
        ];
        if (shownMasks.isNotEmpty) await whole(i, DocPurpose.maskView, mask: s.pick(shownMasks));
      }
    }
    await Future.wait(stores);
    expect(DocRenderExecutor.debugLiveSessions, 0);
  }

  for (final seed in [101, 102, ..._seedsOf(_moreSeeds)]) {
    test('random edits (seed $seed): cached matches cold with new objects', () async {
      await session(seed);
    }, timeout: const Timeout(Duration(minutes: 60)));
  }

  for (final seed in _seedsOf(_historySeeds)) {
    test('random edits (seed $seed, history restore with gated brushes in the snapshot): cached matches cold with new objects', () async {
      await session(seed, history: true);
    }, timeout: const Timeout(Duration(minutes: 60)));
  }
}
