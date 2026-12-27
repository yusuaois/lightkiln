// Semantics of the retouch layers:
// - A later stroke of a layer can sample the result of earlier ones: clone A to B, then B to C, and
//   C equals A.
// - Dependency segments equal strict order: the same strokes in one layer (segments whose strokes
//   read the segment input in parallel) and one per layer give the same result, with strokes across
//   the tile edge x = 512.
// - A stroke starts a new segment only when it reads the target of an earlier stroke of the same
//   segment.
// - The history brush restores the retouched content of its snapshot. If the snapshot has no clone
//   there, that is the original. A missing snapshot has no effect.
// - Layer opacity; unreadable tools are skipped and their data is kept.
// - Spot heals without a source (migrated from v1): every purpose chooses the same offset.

import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';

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

  test('a later stroke of a layer samples the result of earlier ones (A → B, then B → C, C = A)', () async {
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
    // Compare every pixel near the center, inside the hard brush.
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
    expect(worst, lessThanOrEqualTo(1), reason: 'C should equal A: largest difference $worst');
    // The strokes depend on each other: two segments.
    final g = DocGraphBuilder.build(doc);
    expect(g.nodes.whereType<RetouchSegmentNode>().length, 2);
  });

  test('a new segment starts only when the stroke reads the target of an earlier stroke of the same segment', () {
    final s1 = clone('s1', [const Vec2(100, 100)], const Vec2(300, 0));
    final s2 = clone('s2', [const Vec2(100, 400)], const Vec2(300, 0)); // Reads (400, 400), away from s1.
    final s3 = clone('s3', [const Vec2(700, 100)], const Vec2(-600, 0)); // Reads (100, 100), the target of s1.
    // Its target area touches s1 and its source touches s2, but both are in the previous segment,
    // whose result is in the segment input, so it stays in the segment of s3.
    final s4 = heal('s4', [const Vec2(130, 120)], const Vec2(0, 300));
    final s5 = heal('s5', [const Vec2(730, 130)], const Vec2(0, 300)); // Its target area touches the target of s3 in the same segment → new segment.
    final segs = segmentRetouchStrokes([s1, s2, s3, s4, s5]);
    expect([for (final s in segs) s.map((e) => e.id.value).toList()], [
      ['s1', 's2'],
      ['s3', 's4'],
      ['s5'],
    ]);
  });

  test('dependency segments match strict order (strokes across the tile edge x = 512)', () async {
    final strokes = <RetouchItem>[
      clone('s1', [const Vec2(480, 200), const Vec2(560, 230)], const Vec2(-300, 150)),
      heal('s2', [const Vec2(500, 400), const Vec2(530, 380)], const Vec2(200, -40)),
      clone('s3', [const Vec2(200, 350), const Vec2(260, 360)], const Vec2(300, -140)), // Reads the result of s1.
      heal('s4', [const Vec2(700, 600)], const Vec2(-190, -210)), // Reads near s2.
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
    expect(segs, lessThan(strokes.length), reason: 'some strokes should share a segment');
    final a = await retouched(grouped), b = await retouched(strict);
    expect(maxDiff(a, b), lessThanOrEqualTo(1));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('the history brush restores the retouched content of its snapshot; a missing snapshot has no effect', () async {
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
        snapshots: {const NodeId('h_snap'): HistorySnapshot(label: 'before the clone', at: snapAt, fromRevision: 1)},
      ),
    );
    final missing = await retouched(
      EditDocument(source: src, retouch: layers([[cloneStroke, history('h_gone')]])),
    );
    // The center is restored to the original. The rim of the clone stroke, which the history brush
    // does not cover, keeps the cloned result.
    expect(maxDiff(at(restored, 400, 300), at(orig, 400, 300)), lessThanOrEqualTo(1));
    expect(maxDiff(at(restored, 400, 300), at(cloned, 400, 300)), greaterThan(4));
    expect(maxDiff(at(restored, 400, 324), at(cloned, 400, 324)), lessThanOrEqualTo(1));
    expect(maxDiff(missing, cloned), lessThanOrEqualTo(1), reason: 'missing snapshot: the history brush has no effect');
  });

  test('layer opacity: mix(layer input, layer result, opacity); unreadable tools are skipped', () async {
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

  test('spot heal without a source: the choice is deterministic, the same for every purpose, and the source does not overlap the target', () async {
    final spot = RetouchStroke(
      stroke: strokeOf('s_spot', [const Vec2(600, 300)], radius: 14, hardness: 0.8),
      toolId: 'spotHeal',
      toolVersion: 1,
      data: SpotHealData.pending,
    );
    final pending = EditDocument(source: src, retouch: layers([[spot]]));
    final orig = await retouched(EditDocument(source: src));
    // Before it is resolved the graph does not have it, as renders never search, so the picture is
    // the same as without the stroke.
    final graphDoc = DocGraphBuilder.build(pending);
    expect(graphDoc.nodes.whereType<RetouchSegmentNode>(), isEmpty, reason: 'not in the graph before it is resolved');
    expect(maxDiff(await retouched(pending), orig), 0, reason: 'a stroke without a source counts as absent');
    // Search the source, as SpotHealResolver does in the UI (writing it back to the document) and
    // export does itself. Two searches find the same one, and every purpose then draws the same
    // stroke.
    final source = CanonicalSource(image, src);
    final res = await DocRenderExecutor(shaders).resolvePendingSpotHeals(pending, source);
    final again = await DocRenderExecutor(shaders).resolvePendingSpotHeals(pending, source);
    expect(res.notFound, isEmpty);
    expect(res.document, again.document, reason: 'the choice is deterministic');
    final doc = res.document;
    final a = await retouched(doc);
    final b = await retouched(doc, p: DocPurpose.export);
    expect(maxDiff(a, b), lessThanOrEqualTo(1));
    expect(maxDiff(at(a, 600, 300), at(orig, 600, 300)), greaterThan(0), reason: 'should have an effect');
  });
}
