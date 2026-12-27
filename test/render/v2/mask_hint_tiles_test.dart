// Tiles of the mask hint match those pixels of the whole-image mask. When zoomed in, the viewport
// renders `Tap.mask` in the visible tiles, in one batch and with the same keys as the effect.
//
// Compared bit for bit at LOD 0 and 1: brush, linear gradient, radial gradient, geometry
// (perspective + rotation + straighten), components folded in several passes, and masks that read
// the image (luminance range, edge refinement). All tiles of the layer are compared with the
// whole-image render (`render`), which computes nothing from the source to `warp` when the mask
// does not read the image. Small tiles (`TileLayer.debugTileEdge`) split a 768×512 image into a
// dozen tiles, so strokes and gradients cross their edges.
//
// Also in the `mask` group of the device suite. Tiles and whole image run on the same device, so
// backend differences do not show, but sampling and alignment errors do.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/models/perspective_params.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int _w = 768, _h = 512;
const _local = NodeId('l_hint');

Future<Uint8List> _rgba(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;
  final src = sourceOf(_w, _h);

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, seed: 7);
    source = CanonicalSource(image, src);
  });
  tearDownAll(() => image.dispose());
  setUp(() {
    TileLayer.debugTileEdge = 160;
    TileLayer.debugSingleTileMaxEdge = 160;
    DocGraphBuilder.debugEdgeRefine = true;
  });
  tearDown(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    DocGraphBuilder.debugEdgeRefine = false;
  });

  final brush = BrushComponent(
    id: const NodeId('c_brush'),
    strokes: [
      strokeOf('s_1', const [Vec2(40, 60), Vec2(300, 140), Vec2(700, 90)], radius: 45, hardness: 0.3),
      strokeOf('s_2', const [Vec2(100, 450), Vec2(380, 250), Vec2(620, 470)], radius: 30, hardness: 0.8, opacity: 0.6),
    ],
  );
  const linear = LinearGradientComponent(id: NodeId('c_lin'), start: Vec2(150, 100), end: Vec2(520, 380));
  const radial = RadialGradientComponent(
    id: NodeId('c_rad'),
    center: Vec2(400, 260),
    rx: 210,
    ry: 120,
    rotation: 0.4,
    feather: 0.6,
  );
  const effect = {'exposure': 0.8};
  final docs = <String, EditDocument>{
    'brush': EditDocument(
      source: src,
      locals: [
        // Another local adjustment that reads the image and does not affect the mask of this one.
        localOf('l_other', const [LuminanceRangeComponent(id: NodeId('c_other'), curve: LumPresetCurve(LumPreset.midtones))], effect),
        localOf(_local.value, [brush], effect),
      ],
    ),
    'linear': EditDocument(source: src, locals: [localOf(_local.value, const [linear], effect)]),
    'radial': EditDocument(source: src, locals: [localOf(_local.value, const [radial], effect)]),
    'geometry': EditDocument(
      source: src,
      locals: [localOf(_local.value, [brush, linear.copyWith(op: MaskOp.intersect)], effect)],
      geometry: const DocumentGeometry(
        perspective: PerspectiveParams(topLeftX: 0.25, topRightX: -0.2, bottomLeftY: -0.1),
        orient: OrientGeometry(quarterTurns: 1, straighten: -7),
      ),
    ),
    'groups': EditDocument(
      source: src,
      locals: [
        localOf(_local.value, [
          brush,
          for (var i = 0; i < 4; i++)
            BrushComponent(
              id: NodeId('c_more$i'),
              op: i.isEven ? MaskOp.add : MaskOp.subtract,
              strokes: [
                strokeOf('m_$i', [Vec2(120.0 + 130 * i, 80), Vec2(180.0 + 130 * i, 430)], radius: 24.0 + 6 * i),
              ],
            ),
        ], effect),
      ],
    ),
    'range': EditDocument(
      source: src,
      locals: [
        localOf(_local.value, [
          brush,
          const LuminanceRangeComponent(id: NodeId('c_lum'), op: MaskOp.intersect, curve: LumPresetCurve(LumPreset.midtones)),
        ], effect),
      ],
    ),
    'refine': EditDocument(
      source: src,
      locals: [
        localOf(_local.value, [
          BrushComponent(
            id: brush.id,
            strokes: brush.strokes,
            refine: const EdgeRefine(tolerance: 0.4, edgeStrength: 0.8),
          ),
        ], effect),
      ],
    ),
  };
  const readPicture = {'range', 'refine'};

  for (final e in docs.entries) {
    for (final lod in const [0, 1]) {
      test('${e.key}, LOD $lod: every mask hint tile matches those pixels of the whole-image mask', () async {
        final doc = e.value;
        DocRenderRequest req() => DocRenderRequest(
          document: doc,
          purpose: DocPurpose.maskView,
          maskLocal: _local,
          source: source,
          outputLod: lod,
        );
        final ex = DocRenderExecutor(shaders);
        final whole = await ex.render(req());
        for (final kind in const [DocNodeKind.source, DocNodeKind.geometryWarp]) {
          expect(ex.debugRunsOf(kind), readPicture.contains(e.key) ? greaterThan(0) : 0, reason: 'whole-image mask: $kind');
        }
        final wholePx = await _rgba(whole.image);
        final ww = whole.image.width;
        whole.dispose();
        final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.maskView, lod);
        final ids = layer.tiles.toList();
        expect(ids.length, greaterThan(4), reason: 'several tiles are needed to test tile edges');
        final got = <TileId, ui.Image>{};
        await DocRenderExecutor(shaders).renderTiles(req(), ids, (id, img) => got[id] = img);
        expect(got.keys.toSet(), ids.toSet());
        var nonZero = 0;
        for (final id in ids) {
          final r = layer.rectOf(id);
          final px = await _rgba(got[id]!);
          got[id]!.dispose();
          expect(px.length, r.width * r.height * 4);
          for (var y = 0; y < r.height; y++) {
            for (var x = 0; x < r.width; x++) {
              final i = (y * r.width + x) * 4, j = ((r.top + y) * ww + r.left + x) * 4;
              for (var c = 0; c < 4; c++) {
                if (px[i + c] != wholePx[j + c]) {
                  fail('${e.key} LOD $lod: tile $id, (${r.left + x}, ${r.top + y}) channel $c: ${px[i + c]} ≠ whole image ${wholePx[j + c]}');
                }
              }
              if (px[i + 3] != 0) nonZero++;
            }
          }
        }
        expect(nonZero, greaterThan(0), reason: 'the mask is 0 everywhere, so this tests nothing');
      });
    }
  }
}
