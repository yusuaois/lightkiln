// The image read when sampling on the photo: after develop, before local adjustments
// (DocPurpose.developedSample). Also in the mask group of test/device/render_v2_device_suite.dart.
// - The mean of a small patch (averageOverTiles, which draws only the tiles it touches) matches the
//   mean of those pixels in the whole-layer render, at LOD 0, 1 and 2. Local adjustments and
//   sharpen do not affect it, exposure does.
// - Which pixels a patch takes (ViewportRenderNotifier.samplePatch).
// - With the cache, sampling right after the picture was rendered runs neither `warp` nor anything
//   before it, also with denoise on. With sharpen on, denoise does not run again. Sampling the same
//   place again runs nothing.
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/graph/v2/patch_average.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/state/render/viewport_render_state.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 768, kH = 512;

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;
  // Retouch, develop, lens + perspective + rotation + straighten + crop and three local
  // adjustments, plus denoise and sharpen.
  final everything = sampleDocs(kW, kH)['everything']!;
  final full = everything.copyWith(develop: everything.develop.copyWith(denoiseLuma: 40, sharpenAmount: 50));

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(kW, kH);
    source = CanonicalSource(image, sourceOf(kW, kH));
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 64;
  });
  tearDownAll(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    image.dispose();
  });

  DocRenderRequest req(EditDocument d, int lod, {DocPurpose purpose = DocPurpose.developedSample}) =>
      DocRenderRequest(document: d, purpose: purpose, source: source, outputLod: lod);
  TileLayer layerOf(EditDocument d, int lod) => DocRenderExecutor.outputLayer(d, DocPurpose.developedSample, lod);

  /// Pixels of the whole-layer render.
  Future<Uint8List> whole(EditDocument d, int lod) async {
    final r = await DocRenderExecutor(shaders).render(req(d, lod));
    try {
      final layer = layerOf(d, lod);
      expect((r.image.width, r.image.height), (layer.bounds.width, layer.bounds.height));
      return (await r.image.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();
    } finally {
      r.dispose();
    }
  }

  ({double r, double g, double b}) meanOf(Uint8List px, int width, TileRect patch) {
    var r = 0, g = 0, b = 0;
    for (var y = patch.top; y < patch.bottom; y++) {
      for (var x = patch.left; x < patch.right; x++) {
        final o = (y * width + x) * 4;
        r += px[o];
        g += px[o + 1];
        b += px[o + 2];
      }
    }
    final n = 255 * patch.width * patch.height;
    return (r: r / n, g: g / n, b: b / n);
  }

  /// Patches to try on this layer: the middle of a tile, the corner shared by four tiles, the four
  /// corners of the photo, and across the right and bottom edge.
  List<TileRect> patchesOf(TileLayer layer) {
    final w = layer.bounds.width, h = layer.bounds.height;
    return [
      const TileRect.fromLTWH(30, 31, 3, 3),
      const TileRect.fromLTWH(62, 62, 4, 4),
      const TileRect.fromLTWH(0, 0, 2, 2),
      TileRect.fromLTWH(w - 2, 0, 2, 2),
      TileRect.fromLTWH(0, h - 2, 2, 2),
      TileRect.fromLTWH(w - 1, h - 1, 1, 1),
      TileRect.fromLTWH(w - 66, h - 3, 5, 3),
    ];
  }

  group('the mean of a patch matches the mean of those pixels in the whole layer', () {
    for (final lod in [0, 1, 2]) {
      test('LOD $lod', () async {
        final layer = layerOf(full, lod);
        expect(layer.tiles.length, greaterThan(4));
        final px = await whole(full, lod);
        final ex = DocRenderExecutor(shaders);
        for (final patch in patchesOf(layer)) {
          final got = await averageOverTiles(ex, req(full, lod), layer, patch);
          final want = meanOf(px, layer.bounds.width, patch);
          expect(got, isNotNull, reason: '$patch');
          expect(got!.r, closeTo(want.r, 1e-9), reason: '$patch');
          expect(got.g, closeTo(want.g, 1e-9), reason: '$patch');
          expect(got.b, closeTo(want.b, 1e-9), reason: '$patch');
        }
      });
    }

    test('the part of a patch outside the photo does not count, and a patch entirely outside has no result', () async {
      final layer = layerOf(full, 1);
      final px = await whole(full, 1);
      final ex = DocRenderExecutor(shaders);
      final w = layer.bounds.width;
      final got = await averageOverTiles(ex, req(full, 1), layer, TileRect.fromLTWH(w - 2, -3, 9, 5));
      final want = meanOf(px, w, TileRect.fromLTWH(w - 2, 0, 2, 2));
      expect(got!.r, closeTo(want.r, 1e-9));
      expect(got.g, closeTo(want.g, 1e-9));
      expect(got.b, closeTo(want.b, 1e-9));
      expect(await averageOverTiles(ex, req(full, 1), layer, TileRect.fromLTWH(w + 4, 0, 3, 3)), isNull);
    });

    test('it is the image after develop and before local adjustments and sharpen: changing those keeps it, changing the exposure does not', () async {
      final layer = layerOf(full, 0);
      final ex = DocRenderExecutor(shaders);
      const patch = TileRect.fromLTWH(200, 150, 6, 6);
      Future<({double r, double g, double b})> at(EditDocument d, {DocPurpose purpose = DocPurpose.developedSample}) async {
        expect(layerOf(d, 0).bounds, layer.bounds);
        return (await averageOverTiles(ex, req(d, 0, purpose: purpose), layer, patch))!;
      }

      final base = await at(full);
      final first = full.locals.first;
      expect(await at(full.copyWith(locals: [first.copyWith(amount: first.amount * 0.5), ...full.locals.skip(1)])), base);
      expect(await at(full.copyWith(locals: full.locals.skip(1).toList())), base);
      expect(await at(full.copyWith(develop: full.develop.copyWith(sharpenAmount: 0))), base);
      expect(await at(full.copyWith(develop: full.develop.copyWith(sharpenAmount: 90, sharpenRadius: 2))), base);
      final brighter = await at(full.copyWith(develop: full.develop.copyWith(exposure: full.develop.exposure + 0.7)));
      expect(brighter.g, greaterThan(base.g + 0.02));

      // Without any local adjustment the develop result is quantized without dither, which changes
      // each channel by less than a level.
      final plainDoc = full.copyWith(locals: const [], develop: full.develop.copyWith(sharpenAmount: 0));
      final none = await at(plainDoc);
      for (final (a, b) in [(none.r, base.r), (none.g, base.g), (none.b, base.b)]) {
        expect((a - b).abs(), lessThan(1 / 255));
      }
      // It is then also the final picture, unlike with local adjustments and sharpen.
      expect(await at(plainDoc, purpose: DocPurpose.viewport), none);
      final shown = await at(full, purpose: DocPurpose.viewport);
      expect((shown.r - base.r).abs() + (shown.g - base.g).abs() + (shown.b - base.b).abs(), greaterThan(2 / 255));
    });
  });

  group('which pixels a patch takes', () {
    const bounds = TileRect.fromLTWH(0, 0, 1500, 1000);
    TileRect patch(double x, double y, double side, int lod, [TileRect b = bounds]) =>
        ViewportRenderNotifier.samplePatch(ui.Offset(x, y), side, lod, b);

    test('fit: 6000 px shown at 1000, so 3 logical pixels = 18 L0 pixels, or 4 × 4 at LOD 2', () {
      // Pixel i has its center at 4i + 2: [2991, 3009) contains 2994, 2998, 3002 and 3006.
      expect(patch(3000, 2000, 18, 2), const TileRect(748, 498, 752, 502));
    });
    test('1:1: 3 × 3', () {
      expect(patch(100.5, 50.5, 3, 0), const TileRect(99, 49, 102, 52));
      // On the corner shared by four pixels: the left and top side count, the right and bottom do
      // not, so it is still 3 × 3.
      expect(patch(100, 50, 3, 0), const TileRect(98, 48, 101, 51));
    });
    test('8:1: 3 logical pixels are less than half a pixel, so take the pixel that contains the point', () {
      expect(patch(100.5, 50.5, 3 / 8, 0), const TileRect(100, 50, 101, 51));
      expect(patch(100.1, 50.9, 3 / 8, 0), const TileRect(100, 50, 101, 51));
      expect(patch(100.99, 50.01, 0, 0), const TileRect(100, 50, 101, 51));
    });
    test('at the edge of the photo the outside is cut off, and a point outside takes the nearest pixel', () {
      expect(patch(0.2, 0.2, 3, 0), const TileRect(0, 0, 2, 2));
      expect(patch(1499.8, 999.9, 3, 0), const TileRect(1498, 998, 1500, 1000));
      expect(patch(-50, 10.5, 3, 0), const TileRect(0, 9, 1, 12));
      expect(patch(2000, 2000, 3, 0), const TileRect(1499, 999, 1500, 1000));
      // The pixel centers 5990, 5994 and 5998 lie in [5990, 6008).
      expect(patch(5999, 3999, 18, 2), const TileRect(1497, 997, 1500, 1000));
    });
  });

  group('with the cache, sampling right after the picture was rendered', () {
    const mid = TileRect.fromLTWH(30, 31, 3, 3), elsewhere = TileRect.fromLTWH(10, 40, 3, 3);
    const cross = TileRect.fromLTWH(62, 126, 4, 4);

    /// Renders the picture of [d] into the cache first (all tiles at LOD [lod]).
    Future<DocRenderExecutor> shown(EditDocument d, int lod) async {
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      addTearDown(ex.cache!.clear);
      await ex.renderTiles(req(d, lod, purpose: DocPurpose.viewport), layerOf(d, lod).tiles, (_, img) => img.dispose());
      return ex;
    }

    /// Samples once and returns how often each node kind ran, without those that did not run.
    Future<Map<DocNodeKind, int>> sample(DocRenderExecutor ex, EditDocument d, int lod, TileRect patch) async {
      final before = Map.of(ex.debugNodeRuns);
      final layer = layerOf(d, lod);
      final got = await averageOverTiles(ex, req(d, lod), layer, patch);
      final cold = await averageOverTiles(DocRenderExecutor(shaders), req(d, lod), layer, patch);
      expect(got, cold, reason: 'sampling with the cache differs from sampling without it');
      return {
        for (final k in DocNodeKind.values)
          if ((ex.debugNodeRuns[k] ?? 0) != (before[k] ?? 0)) k: (ex.debugNodeRuns[k] ?? 0) - (before[k] ?? 0),
      };
    }

    final denoised = everything.copyWith(develop: everything.develop.copyWith(denoiseLuma: 40));
    for (final lod in [0, 1]) {
      test('LOD $lod without sharpen: runs only develop again, neither geometry nor what precedes it (denoise included), and nothing for the same place again', () async {
        for (final d in [everything, denoised]) {
          final ex = await shown(d, lod);
          expect(await sample(ex, d, lod, mid), {DocNodeKind.develop: 1});
          expect(await sample(ex, d, lod, mid), isEmpty);
          expect(await sample(ex, d, lod, elsewhere), isEmpty, reason: 'another place on the same tile');
          expect(await sample(ex, d, lod, cross), {DocNodeKind.develop: 4});
          expect(await sample(ex, d, lod, cross), isEmpty);
        }
      });

      test('LOD $lod with sharpen: denoise does not run again, the geometry does', () async {
        final ex = await shown(full, lod);
        expect(await sample(ex, full, lod, mid), {
          DocNodeKind.source: 1,
          DocNodeKind.geometryWarp: 1,
          DocNodeKind.develop: 1,
        });
        expect(await sample(ex, full, lod, mid), isEmpty);
        expect(await sample(ex, full, lod, cross), {
          DocNodeKind.source: 1,
          DocNodeKind.geometryWarp: 4,
          DocNodeKind.develop: 4,
        });
        expect(await sample(ex, full, lod, cross), isEmpty);
      });
    }

    test('without local adjustments and sharpen the tiles on screen are the image, and nothing runs', () async {
      final plain = denoised.copyWith(locals: const []);
      final ex = await shown(plain, 0);
      expect(await sample(ex, plain, 0, mid), isEmpty);
      expect(await sample(ex, plain, 0, cross), isEmpty);
    });

    test('when the picture has not been rendered yet, only the tiles the patch touches are drawn', () async {
      final ex = DocRenderExecutor(shaders, cache: TileCache());
      addTearDown(ex.cache!.clear);
      final runs = await sample(ex, denoised, 0, cross);
      expect(runs[DocNodeKind.geometryWarp], 4);
      expect(runs[DocNodeKind.develop], 4);
      expect(runs[DocNodeKind.localApply], isNull);
      expect(runs[DocNodeKind.coverageWarp], isNull);
    });
  });
}
