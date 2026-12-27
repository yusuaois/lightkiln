// Live sessions for the mask hint with tile targets. A stroke that creates a new local adjustment
// (the first stroke of a preset brush) has a session too: the cut comes from the document that
// includes the probe stroke, and the content before the stroke from the document with an empty
// stroke (`DocRenderExecutor._liveBaseRequest`).
//
// After every update the tiles match the cold maskView render of the document with that prefix of
// the stroke, bit for bit. After promotion, rendering the mask hint of the committed document in
// tiles runs no node.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/state/providers.dart' show BrushStrokePlacement;

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/live_strokes.dart';
import '../../helpers/render_helpers.dart';

const int _w = 640, _h = 448;

Future<Uint8List> _rgba(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

bool _same(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;
  final src = sourceOf(_w, _h);

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, seed: 9);
    source = CanonicalSource(image, src);
  });
  tearDownAll(() => image.dispose());
  setUp(() {
    TileLayer.debugTileEdge = 128;
    TileLayer.debugSingleTileMaxEdge = 128;
  });
  tearDown(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
  });

  // Document before the stroke: it has another local adjustment, but not the one this stroke
  // creates.
  final base = EditDocument(
    source: src,
    locals: [
      localOf('l_other', const [LinearGradientComponent(id: NodeId('c_lin'), start: Vec2(0, 0), end: Vec2(600, 400))], const {'exposure': -0.5}),
    ],
  );
  const created = NodeId('l_new'), comp = NodeId('c_new');
  final stroke = strokeOf(
    's_first',
    const [Vec2(60, 80), Vec2(180, 140), Vec2(300, 120), Vec2(420, 260), Vec2(560, 330)],
    radius: 34,
    hardness: 0.5,
  );

  Future<Map<TileId, Uint8List>> coldMask(EditDocument d, Iterable<TileId> ids) async {
    final got = <TileId, ui.Image>{};
    await DocRenderExecutor(shaders).renderTiles(
      DocRenderRequest(document: d, purpose: DocPurpose.maskView, maskLocal: created, source: source, outputLod: 0),
      ids,
      (id, img) => got[id] = img,
    );
    final out = <TileId, Uint8List>{};
    for (final e in got.entries) {
      out[e.key] = await _rgba(e.value);
      e.value.dispose();
    }
    return out;
  }

  for (final neutral in [false, true]) {
    test('a stroke creates the local adjustment (${neutral ? 'neutral effect' : 'dodge'}): the mask session works in tiles, every update matches a cold render, and no node runs after promotion', () async {
      final BrushStrokePlacement p = placeNew(created, comp, neutral ? const {} : const {'exposure': 0.7});
      final cache = TileCache(budgetBytes: 256 << 20);
      addTearDown(cache.clear);
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.maskView, 0);
      final ids = layer.tiles.toList();
      expect(ids.length, greaterThan(6));
      // The local adjustment does not exist before the stroke, so there is no mask hint on screen
      // and no target has an image. The session draws the whole first frame itself.
      final session = await ex.beginLive(
        DocRenderRequest(document: base, purpose: DocPurpose.maskView, maskLocal: created, source: source, outputLod: 0),
        apply: p.apply,
        targets: [for (final id in ids) LiveTarget(layer.rectOf(id))],
      );
      expect(session.affects, isTrue, reason: 'the stroke changes the mask of the new local adjustment');
      final shown = <TileRect, Uint8List>{};
      for (final n in const [1, 2, 4, 5]) {
        final part = strokePrefix(stroke, n);
        final o = await session.update(part);
        expect(o, isNotNull);
        expect(o!.pending, isFalse);
        for (final e in o.images.entries) {
          shown[e.key] = await _rgba(e.value);
        }
        o.dispose();
        expect(shown.length, ids.length, reason: 'the first frame draws every target once as a whole');
        final cold = await coldMask(p.apply(base, part), ids);
        var nonZero = false;
        for (final id in ids) {
          final px = shown[layer.rectOf(id)]!;
          if (!_same(px, cold[id]!)) fail('first $n points: the mask hint of tile $id differs from the cold render');
          for (var i = 3; i < px.length && !nonZero; i += 4) {
            nonZero = px[i] != 0;
          }
        }
        if (n > 1) expect(nonZero, isTrue, reason: 'first $n points: the mask is 0 everywhere, so this tests nothing');
      }
      final fin = strokePrefix(stroke, 5);
      final promo = await session.commit(fin);
      expect(promo.promoted, isTrue);
      await promo.coverageStored;
      promo.dispose();
      final committed = p.apply(base, fin);
      final runs = Map.of(ex.debugNodeRuns);
      final got = <TileId, ui.Image>{};
      await ex.renderTiles(
        DocRenderRequest(document: committed, purpose: DocPurpose.maskView, maskLocal: created, source: source, outputLod: 0),
        ids,
        (id, img) => got[id] = img,
      );
      expect(ex.debugNodeRuns, runs, reason: 'after promotion the committed mask hint comes entirely from the cache');
      final cold = await coldMask(committed, ids);
      for (final e in got.entries) {
        if (!_same(await _rgba(e.value), cold[e.key]!)) fail('committed tile ${e.key} differs from the cold render');
        e.value.dispose();
      }
    });
  }
}
