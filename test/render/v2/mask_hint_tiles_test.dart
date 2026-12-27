// 蒙版提示的 tile ≡ 整图蒙版在那里的像素（7d：放大时视口按可见的 tile 渲染 `Tap.mask`，与效果同一批、同一套键）。
//
// 逐位、同 LOD：画笔、线性渐变、径向渐变各一份，带几何校正（透视 + 旋转 + 拉直）的一份，组件多到要分几个 pass 折叠的
// 一份，要读画面的（明亮度范围、边缘感知）各一份；每份在 LOD 0、1 上把整层的 tile 都画出来，与整图渲染（`render`）裁出来
// 的那一块比。整图渲染时，蒙版不读画面的那几份从源图到 `warp` 都不算。tile 调小（`TileLayer.debugTileEdge`），768×512 的图也分成十几个
// tile，笔画、渐变的边都跨过 tile 的边。设备套件的 `mask` 组里也跑（tile 与整图在同一台设备上逐位相同，后端的差别看
// 不出来，但取样、对齐的错看得出来）。
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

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
        // 别的局部调整要读画面，与这一个的蒙版无关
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
      test('${e.key}，LOD $lod：每个蒙版提示的 tile ≡ 整图的蒙版在那里的像素', () async {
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
          expect(ex.debugRunsOf(kind), readPicture.contains(e.key) ? greaterThan(0) : 0, reason: '整图的蒙版：$kind');
        }
        final wholePx = await _rgba(whole.image);
        final ww = whole.image.width;
        whole.dispose();
        final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.maskView, lod);
        final ids = layer.tiles.toList();
        expect(ids.length, greaterThan(4), reason: '要有好几个 tile 才测得到 tile 的边');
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
                  fail('${e.key} LOD $lod：tile $id 的 (${r.left + x}, ${r.top + y}) 通道 $c：${px[i + c]} ≠ 整图 ${wholePx[j + c]}');
                }
              }
              if (px[i + 3] != 0) nonZero++;
            }
          }
        }
        expect(nonZero, greaterThan(0), reason: '蒙版处处为 0：这个用例什么都没测');
      });
    }
  }
}
