// 修饰层的语义（§3.1.8、§3.5.4 Q6、§3.5.2 H1）
//
// - Q6：同一层里后面的笔画能取样前面笔画的结果：先把 A 仿制到 B，再以 B 为源仿制到 C，C 的内容 = A；
// - 依赖分段与逐笔严格执行一致：同一组笔画放在一层里（按依赖分段，段内并行读段输入）与每笔单独一层
//   （严格逐笔）渲染结果相同；笔画跨过 x = 512（阶段 6 的 tile 边界）；
// - 分段规则本身：读取区域与同段更早笔画的目标相交才开新段；
// - H1 历史修饰画笔：恢复快照时刻的修饰内容（快照里没有这一笔仿制 → 恢复原图）；快照缺失时不生效；
// - 层的不透明度；读不懂的工具跳过、数据保留；
// - 污点修复的待定源点（v1 迁移来的）：各用途选到同一个偏移，结果确定。

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 1024, kH = 768;

RetouchStroke clone(String id, List<Vec2> pts, Vec2 offset, {double r = 20, double h = 0.8}) => RetouchStroke(
  stroke: strokeOf(id, pts, radius: r, hardness: h),
  toolId: 'clone',
  toolVersion: 1,
  data: OffsetToolData(offset),
);

RetouchStroke heal(String id, List<Vec2> pts, Vec2 offset, {double r = 16}) => RetouchStroke(
  stroke: strokeOf(id, pts, radius: r, hardness: 0.6),
  toolId: 'heal',
  toolVersion: 1,
  data: OffsetToolData(offset),
);

RetouchStack layers(List<List<RetouchItem>> ls, {double opacity = 1}) => RetouchStack(
  layers: [
    for (var i = 0; i < ls.length; i++)
      RetouchLayer(id: NodeId('r_l$i'), opacity: opacity, strokes: ls[i]),
  ],
);

Future<Uint8List> readRgba(ui.Image img) async {
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

int maxDiff(Uint8List a, Uint8List b) {
  var m = 0;
  for (var i = 0; i < a.length; i++) {
    m = math.max(m, (a[i] - b[i]).abs());
  }
  return m;
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  final src = sourceOf(kW, kH);

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(kW, kH);
  });

  tearDownAll(() => image.dispose());

  Future<Uint8List> retouched(EditDocument doc, {DocPurpose p = DocPurpose.viewport}) async {
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: doc,
        purpose: p,
        source: CanonicalSource(image, src),
        outputLod: p == DocPurpose.viewport ? 0 : null,
      ),
    );
    final px = await readRgba(r.image);
    r.dispose();
    return px;
  }

  Uint8List at(Uint8List px, int x, int y) =>
      Uint8List.sublistView(px, (y * kW + x) * 4, (y * kW + x) * 4 + 4);

  test('Q6：同一层里后面的笔画取样前面笔画的结果（A → B，再 B → C，C = A）', () async {
    const a = Vec2(200, 200), b = Vec2(500, 300), c = Vec2(800, 500);
    final doc = EditDocument(
      source: src,
      retouch: layers([
        [
          clone('s_ab', [b], a - b, h: 1),
          clone('s_bc', [c], b - c, h: 1),
        ],
      ]),
    );
    final px = await retouched(doc);
    final orig = await retouched(EditDocument(source: src));
    // 中心附近（硬边笔尖内部）逐像素比
    var worst = 0;
    for (var dy = -10; dy <= 10; dy++) {
      for (var dx = -10; dx <= 10; dx++) {
        final pc = at(px, c.x.toInt() + dx, c.y.toInt() + dy);
        final pa = at(orig, a.x.toInt() + dx, a.y.toInt() + dy);
        for (var k = 0; k < 3; k++) {
          worst = math.max(worst, (pc[k] - pa[k]).abs());
        }
      }
    }
    expect(worst, lessThanOrEqualTo(1), reason: 'C 的内容应当等于 A：最大差 $worst');
    // 两笔有依赖：分成两段
    final g = DocGraphBuilder.build(doc);
    expect(g.nodes.whereType<RetouchSegmentNode>().length, 2);
  });

  test('分段规则：读取区域与同段更早笔画的目标相交才开新段', () {
    final s1 = clone('s1', [const Vec2(100, 100)], const Vec2(300, 0));
    final s2 = clone('s2', [const Vec2(100, 400)], const Vec2(300, 0)); // 读 (400, 400)，不碰 s1
    final s3 = clone('s3', [const Vec2(700, 100)], const Vec2(-600, 0)); // 读 (100, 100) = s1 的目标
    // 目标邻域碰到 s1、源碰到 s2，但它们在上一段（段输入已含它们的结果）→ 留在 s3 这一段
    final s4 = heal('s4', [const Vec2(130, 120)], const Vec2(0, 300));
    final s5 = heal('s5', [const Vec2(730, 130)], const Vec2(0, 300)); // 目标邻域碰到同段 s3 的目标 → 新段
    final segs = segmentRetouchStrokes([s1, s2, s3, s4, s5]);
    expect([for (final s in segs) s.map((e) => e.id.value).toList()], [
      ['s1', 's2'],
      ['s3', 's4'],
      ['s5'],
    ]);
  });

  test('依赖分段 ≡ 逐笔严格执行（笔画跨过 x = 512，tile 边界）', () async {
    final strokes = <RetouchItem>[
      clone('s1', [const Vec2(480, 200), const Vec2(560, 230)], const Vec2(-300, 150)),
      heal('s2', [const Vec2(500, 400), const Vec2(530, 380)], const Vec2(200, -40)),
      clone('s3', [const Vec2(200, 350), const Vec2(260, 360)], const Vec2(300, -140)), // 读 s1 的结果
      heal('s4', [const Vec2(700, 600)], const Vec2(-190, -210)), // 读 s2 附近
      clone('s5', [const Vec2(900, 100)], const Vec2(-380, 120)),
      RetouchStroke(
        stroke: strokeOf('s6', [const Vec2(515, 300)], radius: 12),
        toolId: 'spotHeal',
        toolVersion: 1,
        data: const SpotHealData(offset: Vec2(40, 0)),
      ),
    ];
    final grouped = EditDocument(source: src, retouch: layers([strokes]));
    final strict = EditDocument(source: src, retouch: layers([for (final s in strokes) [s]]));
    final segs = DocGraphBuilder.build(grouped).nodes.whereType<RetouchSegmentNode>().length;
    expect(segs, lessThan(strokes.length), reason: '应当有笔画被合进同一段');
    final a = await retouched(grouped), b = await retouched(strict);
    expect(maxDiff(a, b), lessThanOrEqualTo(1));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('H1：历史修饰画笔恢复快照时刻的修饰内容；快照缺失时不生效', () async {
    const t = Vec2(400, 300);
    final cloneStroke = clone('s_c', [t], const Vec2(250, 100), r: 30, h: 1);
    final snapAt = DateTime.utc(2026, 11, 1);
    RetouchStroke history(String? snap) => RetouchStroke(
      stroke: strokeOf('s_h', [t], radius: 12, hardness: 1),
      toolId: 'history',
      toolVersion: 1,
      data: HistoryToolData(snapshotId: snap == null ? null : NodeId(snap)),
    );
    final orig = await retouched(EditDocument(source: src));
    final cloned = await retouched(EditDocument(source: src, retouch: layers([[cloneStroke]])));
    final restored = await retouched(
      EditDocument(
        source: src,
        retouch: layers([
          [cloneStroke, history('h_snap')],
        ]),
        snapshots: {const NodeId('h_snap'): HistorySnapshot(label: '仿制之前', at: snapAt, fromRevision: 1)},
      ),
    );
    final missing = await retouched(
      EditDocument(source: src, retouch: layers([[cloneStroke, history('h_gone')]])),
    );
    // 中心：恢复成原图；仿制笔画的外圈（历史画笔没涂到）：仍是仿制的结果
    expect(maxDiff(at(restored, 400, 300), at(orig, 400, 300)), lessThanOrEqualTo(1));
    expect(maxDiff(at(restored, 400, 300), at(cloned, 400, 300)), greaterThan(4));
    expect(maxDiff(at(restored, 400, 324), at(cloned, 400, 324)), lessThanOrEqualTo(1));
    expect(maxDiff(missing, cloned), lessThanOrEqualTo(1), reason: '快照缺失：历史画笔不生效');
  });

  test('层的不透明度：mix(层输入, 层结果, opacity)；读不懂的工具跳过', () async {
    final s = clone('s_o', [const Vec2(300, 300)], const Vec2(300, 0), r: 30, h: 1);
    final orig = await retouched(EditDocument(source: src));
    final full = await retouched(EditDocument(source: src, retouch: layers([[s]])));
    final half = await retouched(EditDocument(source: src, retouch: layers([[s]], opacity: 0.5)));
    final o = at(orig, 300, 300), f = at(full, 300, 300), h = at(half, 300, 300);
    for (var k = 0; k < 3; k++) {
      expect((h[k] - (o[k] + f[k]) / 2).abs(), lessThanOrEqualTo(1.5));
    }
    final unknown = UnknownRetouchStroke(RawJson(const {'id': 's_u', 'tool': 'future', 'toolV': 9}));
    final withUnknown = await retouched(EditDocument(source: src, retouch: layers([[unknown, s]])));
    expect(maxDiff(withUnknown, full), lessThanOrEqualTo(1));
  });

  test('污点修复的待定源点：选源确定，各用途一致，源区域不与目标重叠', () async {
    final spot = RetouchStroke(
      stroke: strokeOf('s_spot', [const Vec2(600, 300)], radius: 14, hardness: 0.8),
      toolId: 'spotHeal',
      toolVersion: 1,
      data: SpotHealData.pending,
    );
    final pending = EditDocument(source: src, retouch: layers([[spot]]));
    final orig = await retouched(EditDocument(source: src));
    // 没解析之前渲染图里没有它（阶段 7c 起渲染不再现搜）：画出来与没有这一笔相同
    final graphDoc = DocGraphBuilder.build(pending);
    expect(graphDoc.nodes.whereType<RetouchSegmentNode>(), isEmpty, reason: '没解析之前图里不会有它');
    expect(maxDiff(await retouched(pending), orig), 0, reason: '没有源点的一笔等于不在');
    // 搜出源点（界面上由 SpotHealResolver 做、写回文档；导出自己先解析）：两次搜到同一个，之后各用途画的是同一笔
    final source = CanonicalSource(image, src);
    final res = await DocRenderExecutor(shaders).resolvePendingSpotHeals(pending, source);
    final again = await DocRenderExecutor(shaders).resolvePendingSpotHeals(pending, source);
    expect(res.notFound, isEmpty);
    expect(res.document, again.document, reason: '选源确定');
    final doc = res.document;
    final a = await retouched(doc);
    final b = await retouched(doc, p: DocPurpose.export);
    expect(maxDiff(a, b), lessThanOrEqualTo(1));
    expect(maxDiff(at(a, 600, 300), at(orig, 600, 300)), greaterThan(0), reason: '应当生效');
  });
}
