// Pacing by frame (GpuPacer): limits the render work queued on the GPU. It changes only when work
// is submitted, never the pixels.
// - Rasterizer: with a tiny backlog limit one coverage canvas is rasterized many times midway
//   (drawing continues on the result), and large canvases are drawn in cells and joined. Both match
//   drawing it at once bit for bit.
// - Whole-image and tile renders are bit-identical with pacing on (tiny limit) and off.
// - Accounting: one mark per piece of work. With the backlog over the limit, a submission waits for
//   the oldest mark. Before the result is handed over, everything is finished.
// - No image handles leak and no marks are left.
//
// On the host (Skia) pacing is off, so the tests force it on. On devices (Impeller) it is on by
// default, and the raster group of the device suite runs the same tests.
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/graph/gpu_pacer.dart';
import 'package:lightkiln/render/graph/intermediate_format.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/raster/stroke_rasterizer.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int _w = 480, _h = 320;

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// Image handles created during a period and not disposed yet.
class _LiveImages {
  final _live = Set<ui.Image>.identity();
  final _prevCreate = ui.Image.onCreate, _prevDispose = ui.Image.onDispose;
  int created = 0;

  _LiveImages() {
    ui.Image.onCreate = (image) {
      created++;
      _live.add(image);
    };
    ui.Image.onDispose = _live.remove;
  }

  int get count => _live.length;
  String get sizes => [for (final i in _live) '${i.width}×${i.height}'].join(', ');

  void stop() {
    ui.Image.onCreate = _prevCreate;
    ui.Image.onDispose = _prevDispose;
  }
}

/// Strokes of many kinds: a very long polyline (several blocks), scribbling in a small area (needs
/// relays), flow < 1, translucent, erase.
List<Stroke> _strokes() {
  final rnd = math.Random(11);
  Stroke s(String id, List<Vec2> pts, {double radius = 14, double flow = 1, double opacity = 1, StrokeMode mode = StrokeMode.paint}) =>
      Stroke(
        id: NodeId(id),
        mode: mode,
        radius: radius,
        hardness: 0.3 + 0.6 * rnd.nextDouble(),
        flow: flow,
        opacity: opacity,
        points: StrokePoints.fromVecs(pts),
      );
  List<Vec2> walk(int n, double step) {
    var p = Vec2(40 + rnd.nextDouble() * (_w - 80), 40 + rnd.nextDouble() * (_h - 80));
    var th = rnd.nextDouble() * 6.28;
    final out = <Vec2>[p];
    for (var i = 0; i < n; i++) {
      th += (rnd.nextDouble() - 0.5) * 0.8;
      p = Vec2((p.x + math.cos(th) * step).clamp(0, _w.toDouble()), (p.y + math.sin(th) * step).clamp(0, _h.toDouble()));
      out.add(p);
    }
    return out;
  }

  return [
    for (var i = 0; i < 10; i++)
      s('long$i', walk(60 + rnd.nextInt(200), 5), radius: 6 + rnd.nextDouble() * 20, flow: i.isEven ? 1 : 0.6),
    // Scribbles in a small area, which cannot be split and relays in groups of 8 blocks.
    s('scribble', [for (var i = 0; i < 400; i++) Vec2(200 + 30 * math.sin(i * 0.7), 150 + 25 * math.cos(i * 1.3))], radius: 18, flow: 0.5),
    s('soft', walk(90, 6), radius: 30, opacity: 0.5),
    s('erase', walk(120, 6), radius: 16, mode: StrokeMode.erase),
    for (var i = 0; i < 6; i++) s('dot$i', walk(1, 1), radius: 10 + i * 3),
  ];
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
  tearDown(() {
    GpuPacer.debugEnabled = null;
    GpuPacer.debugReset();
  });

  /// Waits until all outstanding marks have finished.
  Future<void> quiet() async {
    for (var i = 0; i < 400 && GpuPacer.debugOutstanding > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(GpuPacer.debugOutstanding, 0, reason: 'some marks did not finish');
  }

  /// Runs [body] with pacing on and a backlog limit of [backlogMs].
  Future<T> paced<T>(double backlogMs, Future<T> Function() body) async {
    GpuPacer.debugReset();
    GpuPacer.debugEnabled = true;
    GpuPacer.backlogMs = backlogMs;
    try {
      final r = await body();
      await quiet();
      return r;
    } finally {
      GpuPacer.debugEnabled = null;
      GpuPacer.debugReset();
    }
  }

  Future<T> unpaced<T>(Future<T> Function() body) async {
    GpuPacer.debugEnabled = false;
    try {
      return await body();
    } finally {
      GpuPacer.debugEnabled = null;
    }
  }

  test('rasterizer: with a tiny backlog limit the canvas is rasterized many times midway, with bit-identical results (whole, region, continued)', () async {
    final r = StrokeRasterizer(shaders);
    final frame = RasterFrame.covering(_w.toDouble(), _h.toDouble(), _w, _h);
    final strokes = _strokes();
    Future<Uint8List> draw({ui.Rect? region, int? split}) async {
      ui.Image? base;
      if (split != null) base = await r.rasterize(frame, strokes.take(split), region: region);
      final img = await r.rasterize(frame, split == null ? strokes : strokes.skip(split), base: base, region: region);
      base?.dispose();
      final px = await _pixels(img);
      img.dispose();
      return px;
    }

    const region = ui.Rect.fromLTRB(100, 60, 380, 260);
    final whole = await unpaced(draw);
    final part = await unpaced(() => draw(region: region));
    expect(r.debugLastFlushes, 0);
    for (final backlog in [0.001, 1.0, 6.0]) {
      final a = await paced(backlog, () async {
        final px = await draw();
        expect(r.debugLastFlushes, backlog < 1 ? greaterThan(1) : greaterThanOrEqualTo(0), reason: 'limit $backlog ms');
        expect(GpuPacer.debugMarks, greaterThan(0));
        return px;
      });
      expect(listEquals(a, whole), isTrue, reason: 'whole, limit $backlog ms');
      final b = await paced(backlog, () => draw(region: region));
      expect(listEquals(b, part), isTrue, reason: 'region, limit $backlog ms');
      final c = await paced(backlog, () => draw(split: 7));
      expect(listEquals(c, whole), isTrue, reason: 'continued, limit $backlog ms');
    }
  });

  test('large canvases drawn in cells and joined match drawing at once bit for bit (whole, region, continued); cells without strokes are not drawn', () async {
    final r = StrokeRasterizer(shaders);
    final frame = RasterFrame.covering(_w.toDouble(), _h.toDouble(), _w, _h);
    final strokes = _strokes();
    Future<Uint8List> draw({ui.Rect? region, int? split, Iterable<Stroke>? only}) async {
      final list = (only ?? strokes).toList();
      ui.Image? base;
      if (split != null) base = await r.rasterize(frame, list.take(split), region: region);
      final img = await r.rasterize(frame, split == null ? list : list.skip(split), base: base, region: region);
      base?.dispose();
      final px = await _pixels(img);
      img.dispose();
      return px;
    }

    // A region that reaches outside the frame, as the coverage frame can be larger than the source.
    const region = ui.Rect.fromLTRB(-40, 20, 420, 300);
    final whole = await unpaced(draw);
    final part = await unpaced(() => draw(region: region));
    expect(r.debugLastCells, 0);
    // A few strokes in the top left corner only: the other cells have none.
    final corner = [for (final s in strokes) if ((s.bounds?.right ?? 1e9) < 200 && (s.bounds?.bottom ?? 1e9) < 160) s];
    final cornerRef = corner.isEmpty ? null : await unpaced(() => draw(only: corner));
    StrokeRasterizer.debugSplitMinPixels = 1;
    addTearDown(() => StrokeRasterizer.debugSplitMinPixels = null);
    for (final backlog in [0.01, 2.0]) {
      final a = await paced(backlog, () async {
        final px = await draw();
        expect(r.debugLastCells, greaterThan(1), reason: 'limit $backlog ms: should be split into cells');
        return px;
      });
      expect(listEquals(a, whole), isTrue, reason: 'whole, limit $backlog ms');
      final b = await paced(backlog, () => draw(region: region));
      expect(listEquals(b, part), isTrue, reason: 'region, limit $backlog ms');
      final c = await paced(backlog, () => draw(split: 9));
      expect(listEquals(c, whole), isTrue, reason: 'continued, limit $backlog ms');
      if (cornerRef != null) {
        final d = await paced(backlog, () async {
          final px = await draw(only: corner);
          return px;
        });
        expect(listEquals(d, cornerRef), isTrue, reason: 'strokes in one corner only, limit $backlog ms');
      }
    }
  });

  test('whole-image and tile renders are bit-identical with pacing on (tiny limit) and off', () async {
    final docs = sampleDocs(_w, _h);
    for (final name in ['locals', 'everything', 'retouch']) {
      final doc = docs[name];
      if (doc == null) continue;
      for (final lod in [0, 1]) {
        final req = DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: source, outputLod: lod);
        Future<Uint8List> whole() async {
          final res = await DocRenderExecutor(shaders).render(req);
          final px = await _pixels(res.image);
          res.dispose();
          return px;
        }

        Future<Map<TileId, Uint8List>> tiles({bool together = false}) async {
          final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, lod);
          final out = <TileId, ui.Image>{};
          final order = <TileId>[];
          await DocRenderExecutor(shaders).renderTiles(
            req,
            layer.tiles.take(8),
            (id, img) {
              out[id] = img;
              order.add(id);
            },
            together: together ? () => true : null,
          );
          expect(order, layer.tiles.take(8).toList(), reason: 'delivered in drawing order');
          final px = <TileId, Uint8List>{};
          for (final e in out.entries) {
            px[e.key] = await _pixels(e.value);
            e.value.dispose();
          }
          return px;
        }

        final w0 = await unpaced(whole);
        final t0 = await unpaced(tiles);
        final w1 = await paced(0.01, whole);
        final t1 = await paced(0.01, () async {
          final t = await tiles();
          expect(GpuPacer.debugWaits, greaterThan(0), reason: '$name lod $lod: should have waited with such a small limit');
          return t;
        });
        // Delivered together at the end, like the batch that replaces outdated tiles.
        final t2 = await paced(0.01, () => tiles(together: true));
        expect(listEquals(w1, w0), isTrue, reason: '$name lod $lod whole image');
        expect(t1.keys.toSet(), t0.keys.toSet());
        expect(t2.keys.toSet(), t0.keys.toSet());
        for (final id in t0.keys) {
          expect(listEquals(t1[id], t0[id]), isTrue, reason: '$name lod $lod tile $id');
          expect(listEquals(t2[id], t0[id]), isTrue, reason: '$name lod $lod tile $id (delivered together)');
        }
      }
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('accounting: one mark per piece of work; over the limit a submission waits for the oldest mark; everything is finished before the result is handed over', () async {
    final probe = await drawProbe();
    addTearDown(probe.dispose);
    await paced(20, () async {
      GpuPacer.submitted(probe, 4);
      expect(GpuPacer.debugMarks, 0, reason: 'not enough for a piece yet');
      expect(GpuPacer.gate, isNull);
      GpuPacer.submitted(probe, 4);
      expect(GpuPacer.debugMarks, 1, reason: '4 + 4 is enough for a piece');
      expect(GpuPacer.gate, isNull, reason: 'backlog 8 is not over 20');
      GpuPacer.submitted(probe, 14);
      expect(GpuPacer.debugMarks, 2);
      expect(GpuPacer.gate, isNotNull, reason: 'backlog 22 > 20');
      // A pass submitted during the wait queues behind it.
      var submitted = false;
      final rec = ui.PictureRecorder();
      ui.Canvas(rec).drawColor(const ui.Color(0xFF336699), ui.BlendMode.src);
      final pic = rec.endRecording();
      final pass = rasterizePass(pic, 8, 8).then((img) {
        submitted = true;
        return img;
      });
      await Future<void>.delayed(Duration.zero);
      expect(submitted, isFalse);
      (await pass).dispose();
      pic.dispose();
      expect(GpuPacer.gate, isNull);
      expect(GpuPacer.debugWaits, 1);
      // Accounting without a mark (deferred passes): the cost goes into the next mark.
      GpuPacer.deferred(3);
      expect(GpuPacer.debugMarks, 2);
      final handed = await GpuPacer.settled(probe);
      expect(identical(handed, probe), isTrue);
      expect(GpuPacer.debugOutstanding, 0, reason: 'everything finished before handing over');
      // Stroke canvases are split into pieces of at least one mark and at least 3 times the cost of
      // copying the base.
      expect(GpuPacer.pieceFull(1, canvasCost: 0.1), isFalse);
      expect(GpuPacer.pieceFull(11, canvasCost: 0.1), isTrue);
      expect(GpuPacer.pieceFull(11, canvasCost: 5), isFalse);
    });
    // When off, it records nothing and does not wait.
    await unpaced(() async {
      GpuPacer.submitted(probe, 1e9);
      expect(GpuPacer.gate, isNull);
      expect(GpuPacer.pieceFull(1e9, canvasCost: 0), isFalse);
      expect(identical(await GpuPacer.settled(probe), probe), isTrue);
    });
  });

  test('no leaked image handles and no outstanding marks after a paced render', () async {
    final doc = sampleDocs(_w, _h)['locals']!;
    final req = DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: source, outputLod: 0);
    // Run once first, so that one-time handles such as the shared placeholder image do not count.
    (await unpaced(() => DocRenderExecutor(shaders).render(req))).dispose();
    final live = _LiveImages();
    addTearDown(live.stop);
    await paced(0.01, () async {
      final res = await DocRenderExecutor(shaders).render(req);
      res.dispose();
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      await DocRenderExecutor(shaders).renderTiles(req, layer.tiles.take(6), (id, img) => img.dispose());
    });
    // Marks are not awaited: the readbacks of the last ones, each holding a 1×1 image, can finish
    // after the render returns, which is common on devices.
    for (var i = 0; i < 400 && GpuPacer.debugOutstanding > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(GpuPacer.debugOutstanding, 0, reason: 'the pacer still has outstanding marks');
    // With the marks at zero, earlier marks whose readback arrives late still hold a 1×1 image
    // each, because a later one that is read first also completes the earlier ones. Wait a little
    // more; a real leak never reaches zero.
    for (var i = 0; i < 400 && live.count > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(live.created, greaterThan(20));
    expect(live.count, 0, reason: '${live.count} image handles not disposed: ${live.sizes}');
  });
}

/// A 4×4 image that serves [GpuPacer.drain] as the most recent pass.
Future<ui.Image> drawProbe() async {
  final rec = ui.PictureRecorder();
  ui.Canvas(rec).drawColor(const ui.Color(0xFF808080), ui.BlendMode.src);
  final pic = rec.endRecording();
  try {
    return await pic.toImage(4, 4);
  } finally {
    pic.dispose();
  }
}
