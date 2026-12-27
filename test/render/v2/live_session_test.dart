// 实时会话（阶段 7b，§3.2.8 的核心验收）：涂抹中每帧的画面就是最终结果，松手时晋升为缓存。
//
// 用脚本合成一笔、分帧喂给 `DocRenderExecutor.beginLive` 开的会话。「画面」= 各个目标（tile，或者整层的那一张）
// 落笔前的图，会话给了新的就换上它的（补丁已经并进去的整张图）。判据：
//   ① 提交前最后一帧 ≡ 提交后从头渲染（新的执行器、没有缓存），逐位：画、擦、压力控制大小 / 流量、不透明度 < 1、
//      软硬不同的笔尖；文档没有几何、带旋转 + 拉直 + 裁剪、透视、镜头校正、全都有（修饰层、相减 / 相交的组件、
//      明亮度范围、锐化）；L0 / L1 / L2；目标是 tile 时和只有整层一张（基层）时；
//   ② 途中每隔几帧 ≡「文档 + 这一笔的前缀」的冷渲染；
//   ③ 晋升：commit 之后带缓存渲染提交后的文档，一个节点都不执行（debugNodeRuns 不变），结果与会话交出来的、与冷
//      渲染都逐位相同；这个组件在输出空间的覆盖率、在规范层的覆盖率也晋升了（之后改这个局部调整的数量：不重新
//      warp、不重画笔画）；
//   ④ cancel 之后缓存里的条目数与开会话之后相同，没有活着的图句柄，落笔前的文档照常命中；
//   ⑤ 提交后立刻撤销：落笔前的文档的 tile 还是原来的像素（没有残留）；
//   ⑥ 涂抹中视口变了（换了层、换了目标）：另开一个会话接着出，结果仍 ≡ 冷渲染。
// 另外：渲染图的结构因为这一笔而变（空的画笔组件第一次有笔画、新建的组件）时整块重画一次；效果是中性的局部调整
// 不出补丁；蒙版提示（maskView）的会话；目标没有图 / 图是别的文档的；笔画伸出目标之外；补丁确实只是一小块。
//
// 恢复历史画面（文件末尾那一组）：画进它的蒙版（单个画笔、画笔和明亮度范围相交、反相、要分组折叠）、这一笔新建它、在带它的
// 文档里画参数画笔和修饰笔画——①②③⑤ 照旧；
// 快照的画面是会话拿着的检查点：不在手上时不算备好，备好之后每一帧不建子执行状态、子图一个矩形都不算；按矩形
// 记的备忘不随帧数长；补丁上每压一个别的恢复历史画面，每帧比压一个同样蒙版的参数局部调整多一个 pass；快照的调色
// 用了 LUT 文件时晋升的键照样对得上。
//
// 也在真机上跑（设备套件的 live 组）：`fvm flutter run test/render/v2/live_session_test.dart -d <设备>`
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/render/dither.dart';
import 'package:e4pix/render/graph/intermediate_format.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/graph/v2/mask_fold.dart' show maskFoldGroups;
import 'package:e4pix/render/source_pixels.dart';
import 'package:e4pix/render/source_pyramid.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/render/raster/stroke_fold.dart';
import 'package:e4pix/retouch/retouch_runtime.dart' show healHaloForRadius;

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/test_lut.dart';
import '../../helpers/viewport_harness.dart' show LiveImages;

const int kW = 768, kH = 512;
const _local = NodeId('l_brush'), _comp = NodeId('c_brush');

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// 一笔的前 [n] 个点（同一个缓冲区上的视图，像采样器交出来的那样）
Stroke _prefix(Stroke s, int n) => s.copyWith(
  points: StrokePoints(
    xy: Float32List.sublistView(s.points.xy, 0, 2 * n),
    pressure: Uint8List.sublistView(s.points.pressure, 0, n),
    dt: Uint16List.sublistView(s.points.dt, 0, n),
  ),
);

/// 提交时的那一笔：点另拷一份（`StrokeInputSampler.toStrokePoints` 也是拷贝）
Stroke _committed(Stroke s) => s.copyWith(
  points: StrokePoints(
    xy: Float32List.fromList(s.points.xy),
    pressure: Uint8List.fromList(s.points.pressure),
    dt: Uint16List.fromList(s.points.dt),
  ),
);

/// [s] 的点换上 0.2 → 0.8 → 0.2 的压力，映射是笔的一笔开着两个选项时写的那种（gamma 曲线、大小和流量各有下限）
Stroke _pressed(Stroke s, {double minSize = 0.2}) {
  final n = s.points.length;
  return s.copyWith(
    pressure: PressureMapping(size: true, flow: true, curve: 'gamma:0.5', minSize: minSize, minFlow: 0.1),
    points: StrokePoints.fromVecs(
      [...s.points.points],
      pressure01: [for (var i = 0; i < n; i++) 0.2 + 0.6 * (1 - (2 * i / (n - 1) - 1).abs())],
    ),
  );
}

/// 合成的一笔：从 [from]（C 坐标）出发的随机游走，[points] 个点、相邻点隔 [step] 个 C 像素上下，带随机的压力
Stroke _walk(
  int seed,
  Vec2 from, {
  int points = 90,
  double step = 5,
  double radius = 12,
  double hardness = 0.7,
  double flow = 1,
  double opacity = 1,
  StrokeMode mode = StrokeMode.paint,
  PressureMapping pressure = PressureMapping.none,
  ui.Rect? within,
}) {
  final r = math.Random(seed);
  final b = within ?? const ui.Rect.fromLTWH(30, 30, kW - 60, kH - 60);
  var x = from.x, y = from.y;
  var th = r.nextDouble() * 2 * math.pi;
  var p = 0.3 + 0.5 * r.nextDouble();
  final pts = <Vec2>[], pr = <double>[];
  for (var i = 0; i < points; i++) {
    pts.add(Vec2(x, y));
    pr.add(p);
    th += (r.nextDouble() - 0.5) * 0.8;
    final s = step * (0.5 + r.nextDouble());
    x += math.cos(th) * s;
    y += math.sin(th) * s;
    if (x < b.left || x > b.right) {
      th = math.pi - th;
      x = x.clamp(b.left, b.right);
    }
    if (y < b.top || y > b.bottom) {
      th = -th;
      y = y.clamp(b.top, b.bottom);
    }
    p = (p + (r.nextDouble() - 0.5) * 0.3).clamp(0.05, 1.0);
  }
  return Stroke(
    id: const NodeId('s_live'),
    mode: mode,
    radius: radius,
    hardness: hardness,
    flow: flow,
    opacity: opacity,
    pressure: pressure,
    points: StrokePoints.fromVecs(pts, pressure01: pr),
  );
}

/// 在画面中间的一小块（或者 [within]）里来回涂的一笔，1500 个点：同一处叠着几十块
Stroke _scrub(int seed, {double radius = 14, ui.Rect? within}) => _walk(
  seed,
  const Vec2(kW / 2, kH / 2),
  points: 1500,
  step: 7,
  radius: radius,
  hardness: 0.6,
  flow: 0.4,
  pressure: const PressureMapping(size: true, flow: true, minSize: 0.3),
  within: within ?? const ui.Rect.fromLTWH(kW / 2 - 60, kH / 2 - 45, 120, 90),
);

/// 把一笔追加到局部调整 [local] 的画笔组件 [comp]（与 `LocalAdjustmentActions.addStroke` 同一种改法）
LiveStrokeApply _into([NodeId local = _local, NodeId comp = _comp]) =>
    (d, s) => d.updateLocal(
      local,
      (l) => l.updateComponent(comp, (c) => (c as BrushComponent).copyWith(strokes: [...c.strokes, s])),
    );

/// 把一笔作为仿制笔画（取样偏移 [offset]，C 像素）追加到最后一个修饰层；没有修饰层时新建一层（id 是固定的：
/// 放法要是纯函数）。与 overlay 提交一笔仿制同一种改法
LiveStrokeApply _clone(Vec2 offset) => (d, s) => d.appendRetouchStroke(
  RetouchStroke(stroke: s, toolId: 'clone', toolVersion: 1, data: OffsetToolData(offset)),
  newLayerId: const NodeId('r_live'),
);

/// 把一笔作为历史画笔笔画追加进去，读快照 [id]；[snapshot] 不为 null 而文档里还没有这个快照时一起写进去
/// 把一笔作为修复笔画（取样偏移 [offset]，C 像素）追加到最后一个修饰层；没有修饰层时新建一层
LiveStrokeApply _heal(Vec2 offset) => (d, s) => d.appendRetouchStroke(
  RetouchStroke(stroke: s, toolId: 'heal', toolVersion: 1, data: OffsetToolData(offset)),
  newLayerId: const NodeId('r_live'),
);

LiveStrokeApply _history(NodeId id, HistorySnapshot? snapshot) => (d, s) {
  final next = snapshot == null || d.snapshots.containsKey(id) ? d : d.withSnapshot(id, snapshot);
  return next.appendRetouchStroke(
    RetouchStroke(stroke: s, toolId: 'history', toolVersion: 1, data: HistoryToolData(snapshotId: id)),
    newLayerId: const NodeId('r_live'),
  );
};

/// 「画面」：各个目标落笔前的图 + 会话这一刻要显示的东西
class _Screen {
  _Screen(this.targets);

  /// 目标的矩形 → 落笔前的图（null = 没有）
  final Map<TileRect, ui.Image?> targets;
  LiveOverlay? overlay;

  void show(LiveOverlay? o) {
    if (o == null) return;
    overlay?.dispose();
    overlay = o;
  }

  /// 各个目标现在的像素：会话给了整张的用它的，否则是落笔前的图
  Future<Map<TileRect, Uint8List>> pixels() async {
    final o = overlay;
    final out = <TileRect, Uint8List>{};
    for (final e in targets.entries) {
      final rect = e.key;
      final img = o?.images[rect] ?? e.value;
      if (img == null) continue;
      expect((img.width, img.height), (rect.width, rect.height));
      out[rect] = await _pixels(img);
    }
    return out;
  }

  void dispose() {
    overlay?.dispose();
    overlay = null;
    for (final img in targets.values) {
      img?.dispose();
    }
  }
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late CanonicalSource source;
  final docs = sampleDocs(kW, kH);

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(kW, kH);
    source = CanonicalSource(image, sourceOf(kW, kH));
    TileLayer.debugTileEdge = 128;
    TileLayer.debugSingleTileMaxEdge = 128;
  });
  tearDownAll(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    LiveSession.debugSettleAfter = null;
    LiveSession.debugCellEdge = null;
    LiveSession.debugTipMargin = null;
    image.dispose();
  });
  // 这里核对的是每一帧的真实结果：没备好时在 update 里等（笔迹兜底另有一组，见文件末尾）
  setUp(() => LiveSession.debugWaitForCoverage = true);
  tearDown(() {
    LiveSession.debugSettleAfter = null;
    LiveSession.debugCellEdge = null;
    LiveSession.debugTipMargin = null;
    LiveSession.debugWaitForCoverage = false;
    LiveSession.debugReadMargin = null;
    StrokeFold.debugCellEdge = null;
    DocGraphBuilder.debugAutoMask = false;
  });

  TileCache newCache() => TileCache(budgetBytes: 512 << 20, availableMemory: () => null);

  DocRenderRequest req(EditDocument d, int lod, {NodeId? mask}) => DocRenderRequest(
    document: d,
    purpose: mask == null ? DocPurpose.viewport : DocPurpose.maskView,
    maskLocal: mask,
    source: source,
    outputLod: lod,
  );

  /// 不带缓存的冷渲染：输出层里 [rects] 各自的像素
  Future<Map<TileRect, Uint8List>> cold(EditDocument d, int lod, Iterable<TileRect> rects, {NodeId? mask}) async {
    final out = <TileRect, Uint8List>{};
    await DocRenderExecutor(shaders).renderRegions(req(d, lod, mask: mask), [rects.toList()], (rect, img) async {
      out[rect] = await _pixels(img);
    });
    return out;
  }

  /// 带缓存渲染 [d] 的 [ids]：图和内容键
  Future<Map<TileId, ({ui.Image image, int key})>> tilesOf(
    DocRenderExecutor ex,
    EditDocument d,
    int lod,
    Iterable<TileId> ids,
  ) async {
    final keys = <TileId, int>{};
    final images = <TileId, ui.Image>{};
    await ex.renderTiles(req(d, lod), ids, (id, img) => images[id] = img, want: (id, key) {
      keys[id] = key;
      return true;
    });
    return {for (final id in images.keys) id: (image: images[id]!, key: keys[id]!)};
  }

  void expectSame(Map<TileRect, Uint8List> got, Map<TileRect, Uint8List> want, String where) {
    expect(got.keys.toSet(), want.keys.toSet(), reason: '$where：目标不全');
    for (final rect in want.keys) {
      final a = got[rect]!, b = want[rect]!;
      if (listEquals(a, b)) continue;
      var n = 0, worst = 0, first = -1;
      for (var i = 0; i < a.length; i++) {
        if (a[i] != b[i]) {
          n++;
          worst = math.max(worst, (a[i] - b[i]).abs());
          if (first < 0) first = i;
        }
      }
      final px = first ~/ 4;
      fail('$where：$rect 有 $n 个字节与冷渲染不同（最大差 $worst 级；第一处在 '
          '(${rect.left + px % rect.width}, ${rect.top + px ~/ rect.width})）');
    }
  }

  /// 一个完整的场景：落笔前的文档 [base] 带缓存渲染出目标 → 开会话 → 分帧喂 [stroke]（途中抽查）→ 最后一帧 →
  /// 提交 → 晋升的核对。[whole]：目标是整层的一张（基层），否则是 [ids]（默认这一层全部的 tile）
  Future<({LiveSession session, int frames})> scenario(
    String name, {
    required EditDocument base,
    required Stroke stroke,
    required int lod,
    LiveStrokeApply? apply,
    bool whole = false,
    List<TileId> Function(TileLayer layer)? ids,
    int seed = 7,
    int checkEvery = 9,
    bool expectRebase = false,
    Future<void> Function(LiveSession s)? beforeFrames,
    Future<void> Function(LiveSession s)? afterFrames,
    bool dropCoverage = false,
    Future<void> Function(int frame, LiveSession s)? onFrame,
    bool retouch = false,
    bool canonPromoted = true,
    void Function(DocRenderExecutor ex)? executor,
  }) async {
    final put = apply ?? _into();
    final cache = newCache();
    final ex = DocRenderExecutor(shaders, cache: cache);
    executor?.call(ex);
    final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
    final tileIds = whole ? const <TileId>[] : (ids?.call(layer) ?? layer.tiles);
    final liveTargets = <LiveTarget>[];
    final screen = _Screen({});
    if (whole) {
      final r = await ex.render(req(base, lod));
      screen.targets[layer.bounds] = r.image;
      liveTargets.add(LiveTarget(layer.bounds, image: r.image));
    } else {
      final tiles = await tilesOf(ex, base, lod, tileIds);
      for (final id in tileIds) {
        final rect = layer.rectOf(id);
        screen.targets[rect] = tiles[id]!.image;
        liveTargets.add(LiveTarget(rect, image: tiles[id]!.image, key: tiles[id]!.key));
      }
    }
    final rects = screen.targets.keys.toList();
    // 落笔前缓存里没有这个组件已提交的覆盖率（手机上缓存满了时的情形）：清掉缓存，检查点由会话现算
    if (dropCoverage) cache.clear();
    final refPoints = ex.debugRefPoints;
    final session = await ex.beginLive(req(base, lod), apply: put, targets: liveTargets);
    expect(session.affects, isTrue, reason: '$name：这一笔应当影响画面');
    expect(session.rebases, expectRebase, reason: '$name：渲染图的结构${expectRebase ? '应当' : '不应当'}变');
    final n = stroke.points.length;
    final r = math.Random(seed);
    var have = 0, frame = 0;
    try {
      await beforeFrames?.call(session);
      while (have < n) {
        // 每帧来 1–5 个点（120 Hz 的输入对 60 Hz 的帧是 2 个；卡一下就是好几个）
        have = math.min(n, have + 1 + r.nextInt(5));
        screen.show(await session.update(_prefix(stroke, have)));
        frame++;
        await onFrame?.call(frame, session);
        if (frame % checkEvery == 0 && have < n) {
          // ② 途中的帧 ≡「文档 + 这一笔的前缀」的冷渲染
          expectSame(
            await screen.pixels(),
            await cold(put(base, _prefix(stroke, have)), lod, rects),
            '$name，第 $frame 帧（$have / $n 个点）',
          );
        }
      }
      // 没有新的点：再来一次什么都不变
      expect(await session.update(_prefix(stroke, n)), isNull, reason: '$name：没有新的点时不该有新的补丁');
      await afterFrames?.call(session);
      // ① 提交前最后一帧 ≡ 提交后从头渲染
      final fin = _committed(stroke);
      final committed = put(base, fin);
      final want = await cold(committed, lod, rects);
      expectSame(await screen.pixels(), want, '$name，最后一帧');

      // ③ 晋升
      final canonStoredBefore = LiveSession.debugCanonStored;
      final levelReads = ex.debugRefLevelReads;
      final promo = await session.commit(fin);
      await promo.coverageStored;
      expect(DocRenderExecutor.debugLiveSessions, 0);
      // 交出来的图：键变了的目标提交后的像素
      for (final e in promo.finals.entries) {
        expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '$name：晋升的 ${e.key} ≠ 冷渲染');
      }
      // 清过缓存的（dropCoverage）：没有被这一笔碰到、键也没有变的目标不由晋升放进缓存，它们要重新渲染——只比像素
      final runsBefore = Map.of(ex.debugNodeRuns);
      final strokesBefore = ex.debugStrokesDrawn;
      final after = <TileRect, Uint8List>{};
      if (whole) {
        final res = await ex.render(req(committed, lod));
        after[layer.bounds] = await _pixels(res.image);
        res.dispose();
      } else {
        final tiles = await tilesOf(ex, committed, lod, tileIds);
        for (final id in tileIds) {
          final rect = layer.rectOf(id);
          after[rect] = await _pixels(tiles[id]!.image);
          final f = promo.finals[rect];
          if (f != null) expect(tiles[id]!.key, f.key, reason: '$name：晋升的键 ≠ 提交后的文档的键（$rect）');
          tiles[id]!.image.dispose();
        }
      }
      if (!dropCoverage) {
        expect(ex.debugNodeRuns, runsBefore, reason: '$name：晋升之后渲染提交后的文档，不该再执行任何节点');
        expect(ex.debugStrokesDrawn, strokesBefore, reason: '$name：晋升之后不该再画笔画');
      }
      expectSame(after, want, '$name，晋升之后带缓存渲染');
      // 颜色门：参照色取的那一层、各个点的参照色，松手和之后的渲染都沿用会话的
      expect(ex.debugRefLevelReads, levelReads, reason: '$name：松手之后不该再读回参照色取的那一层');
      expect(ex.debugRefPoints - refPoints, lessThanOrEqualTo(n), reason: '$name：这一笔的每个点只该取一次参照色');
      promo.dispose();

      // 修饰笔画：规范空间那一侧也存回去了（[canonPromoted] 为 false：层不透明度 < 1 的不存，之后照常现算）
      if (retouch && !canonPromoted) {
        expect(LiveSession.debugCanonStored, canonStoredBefore, reason: name);
        final tweaked = committed.copyWith(develop: committed.develop.copyWith(exposure: committed.develop.exposure + 0.2));
        final got = <TileRect, Uint8List>{};
        if (whole) {
          final res = await ex.render(req(tweaked, lod));
          got[layer.bounds] = await _pixels(res.image);
          res.dispose();
        } else {
          final tiles = await tilesOf(ex, tweaked, lod, tileIds);
          for (final id in tileIds) {
            got[layer.rectOf(id)] = await _pixels(tiles[id]!.image);
            tiles[id]!.image.dispose();
          }
        }
        expectSame(got, await cold(tweaked, lod, rects), '$name，晋升之后改调色');
      }
      if (retouch && canonPromoted) {
        expect(LiveSession.debugCanonStored, canonStoredBefore + 1, reason: '$name：规范空间那一侧没有存回去');
        // 下一笔开会话：检查点（各个目标的、规范空间的）都直接在缓存里，不用备
        final again = await ex.beginLive(req(committed, lod), apply: put, targets: [
          for (final t in liveTargets) LiveTarget(t.rect),
        ]);
        expect(again.debugCanonPinned, isTrue, reason: '$name：下一笔的规范空间检查点应当直接在缓存里');
        expect(again.readyToStart, isTrue, reason: '$name：下一笔应当不用备');
        again.cancel();
        // 之后改调色：这一笔（和别的修饰笔画）不重画——只有基层时修饰段一个都不执行，按 tile 时一个补丁都不算
        final tweaked = committed.copyWith(develop: committed.develop.copyWith(exposure: committed.develop.exposure + 0.2));
        final before = Map.of(ex.debugNodeRuns);
        final patches = ex.debugPatchesComputed, drawn = ex.debugStrokesDrawn;
        final got = <TileRect, Uint8List>{};
        if (whole) {
          final res = await ex.render(req(tweaked, lod));
          got[layer.bounds] = await _pixels(res.image);
          res.dispose();
        } else {
          final tiles = await tilesOf(ex, tweaked, lod, tileIds);
          for (final id in tileIds) {
            got[layer.rectOf(id)] = await _pixels(tiles[id]!.image);
            tiles[id]!.image.dispose();
          }
        }
        int delta(DocNodeKind k) => (ex.debugNodeRuns[k] ?? 0) - (before[k] ?? 0);
        expect(delta(DocNodeKind.retouchSegment), 0, reason: '$name：改调色不该重跑修饰段');
        expect(ex.debugPatchesComputed, patches, reason: '$name：改调色不该重算修饰的补丁');
        expect(ex.debugStrokesDrawn, drawn, reason: '$name：改调色不该重画笔画');
        expectSame(got, await cold(tweaked, lod, rects), '$name，晋升之后改调色');
      }

      // 覆盖率也晋升了：改这个局部调整的数量，warp 的结果、组件的覆盖率都还在，只剩 local_apply（和锐化）
      if (!retouch && !whole && !dropCoverage && committed.localById(_local) != null) {
        final tweaked = committed.updateLocal(_local, (l) => l.copyWith(amount: 0.6));
        final before = Map.of(ex.debugNodeRuns);
        final drawn = ex.debugStrokesDrawn;
        final tiles = await tilesOf(ex, tweaked, lod, tileIds);
        final got = <TileRect, Uint8List>{};
        for (final id in tileIds) {
          got[layer.rectOf(id)] = await _pixels(tiles[id]!.image);
          tiles[id]!.image.dispose();
        }
        int delta(DocNodeKind k) => (ex.debugNodeRuns[k] ?? 0) - (before[k] ?? 0);
        expect(delta(DocNodeKind.geometryWarp), 0, reason: '$name：改数量不该重新 warp');
        expect(delta(DocNodeKind.coverageWarp), 0, reason: '$name：这个组件在输出空间的覆盖率应当已经晋升');
        expect(ex.debugStrokesDrawn, drawn, reason: '$name：改数量不该重画笔画');
        expectSame(got, await cold(tweaked, lod, rects), '$name，晋升之后改数量');
      }

      // ⑤ 提交后立刻撤销：落笔前的文档的画面还是原来的（没有残留）
      final undone = <TileRect, Uint8List>{};
      if (whole) {
        final res = await ex.render(req(base, lod));
        undone[layer.bounds] = await _pixels(res.image);
        res.dispose();
      } else {
        final tiles = await tilesOf(ex, base, lod, tileIds);
        for (final id in tileIds) {
          undone[layer.rectOf(id)] = await _pixels(tiles[id]!.image);
          tiles[id]!.image.dispose();
        }
      }
      expectSame(undone, await cold(base, lod, rects), '$name，提交后撤销');
    } finally {
      session.cancel();
      screen.dispose();
      cache.clear();
    }
    return (session: session, frames: frame);
  }

  final cx = kW / 2, cy = kH / 2;

  /// 「全都有」的文档再加锐化，并让这一笔所在的局部调整带上相减的画笔组件和相交的明亮度范围（[range]：换成别的范围组件）
  EditDocument rich({MaskComponent? range}) {
    final d = docs['everything']!;
    return d.copyWith(
      develop: d.develop.copyWith(sharpenAmount: 60, sharpenRadius: 1.2),
      locals: [
        for (final l in d.locals)
          if (l.id == _local)
            l.copyWith(
              components: [
                ...l.components,
                BrushComponent(
                  id: const NodeId('c_sub'),
                  op: MaskOp.subtract,
                  opacity: 0.7,
                  strokes: [strokeOf('s_sub', [Vec2(cx - 90, cy - 20), Vec2(cx + 40, cy + 30)], radius: 22)],
                ),
                range ??
                    const LuminanceRangeComponent(
                      id: NodeId('c_range'),
                      op: MaskOp.intersect,
                      curve: LumPresetCurve(LumPreset.midtones),
                    ),
              ],
            )
          else
            l,
      ],
    );
  }

  EditDocument withLocals(String geometry) =>
      docs[geometry]!.copyWith(develop: docs['locals']!.develop, locals: docs['locals']!.locals);

  group('①②③⑤ 一笔分帧画完：途中 ≡ 前缀的冷渲染，最后一帧 ≡ 提交后，晋升之后全部命中', () {
    test('没有几何，L0，tile：画', () async {
      final r = await scenario(
        '没有几何 L0',
        base: docs['locals']!,
        stroke: _walk(1, Vec2(cx - 120, cy - 30)),
        lod: 0,
        afterFrames: (s) async {
          // 补丁确实只是一小块：没有整块重画过目标，没有退回「整个目标」，每帧一两块
          expect(s.debugFullTargets, 0);
          expect(s.debugFallbacks, 0);
          expect(s.debugPatches, lessThanOrEqualTo(s.debugFrames * 4));
          // 平均每帧的补丁不到这一层的 1 / 20：重画的是笔尖附近的一小块（这一笔半径 12、每块 32 个点），不是碰到的 tile
          expect(s.debugPatchPixels / s.debugFrames, lessThan(kW * kH / 20));
          expect(s.debugSettles, greaterThan(0), reason: '这一笔够长，中途应当定过底图');
        },
      );
      expect(r.frames, greaterThan(20));
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('同一个局部调整里另一个组件带边缘感知（几何要重采样，L0 / L1）：画进不带的那个照常开会话', () async {
      DocGraphBuilder.debugEdgeRefine = true;
      addTearDown(() => DocGraphBuilder.debugEdgeRefine = false);
      for (final lod in [0, 1]) {
        await scenario(
          '旁边的组件带边缘感知 L$lod',
          base: docs['refine']!,
          stroke: _walk(21 + lod, Vec2(cx + 30, cy + 40), radius: 18),
          lod: lod,
          apply: _into(const NodeId('l_refine'), const NodeId('c_plain')),
        );
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('边缘感知关着（产品的默认）：画进带 refine 的组件照常开会话（几何要重采样，L0 / L1）', () async {
      for (final lod in [0, 1]) {
        await scenario(
          '画进带 refine 的组件 L$lod',
          base: docs['refine']!,
          stroke: _walk(131 + lod, Vec2(cx - 60, cy - 40), radius: 18),
          lod: lod,
          apply: _into(const NodeId('l_refine'), const NodeId('c_refine')),
        );
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('没有几何，L1，tile：擦、不透明度 0.6、软边', () async {
      await scenario(
        '擦 L1',
        base: docs['locals']!,
        stroke: _walk(2, Vec2(cx - 150, cy - 50), radius: 26, hardness: 0.15, opacity: 0.6, mode: StrokeMode.erase),
        lod: 1,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('没有几何，L2，只有基层（整层一张）：压力控制大小', () async {
      await scenario(
        '基层 L2',
        base: docs['locals']!,
        stroke: _walk(3, Vec2(cx - 100, cy), radius: 30, pressure: const PressureMapping(size: true, minSize: 0.2)),
        lod: 2,
        whole: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('旋转 90° + 拉直 3° + 裁剪，L0，tile：流量 0.5、压力控制流量', () async {
      await scenario(
        '拉直 L0',
        base: withLocals('crop'),
        stroke: _walk(4, Vec2(cx - 60, cy - 40), radius: 16, hardness: 0.4, flow: 0.5, pressure: const PressureMapping(flow: true)),
        lod: 0,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('透视，L0，tile：压力控制大小和流量', () async {
      await scenario(
        '透视 L0',
        base: withLocals('perspective'),
        stroke: _walk(
          5, Vec2(cx - 140, cy - 60), //
          radius: 18, flow: 0.7, pressure: const PressureMapping(size: true, flow: true, minSize: 0.3),
        ),
        lod: 0,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('没有几何，L0，tile：笔的一笔（gamma 曲线、大小和流量的下限，压力 0.2 → 0.8 → 0.2）', () async {
      await scenario(
        '笔 L0',
        base: docs['locals']!,
        stroke: _pressed(_walk(8, Vec2(cx - 120, cy - 30), radius: 16, hardness: 0.6)),
        lod: 0,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('没有几何，L1，tile：笔的一笔，小画笔（最轻处在这一层上是细线）', () async {
      await scenario(
        '笔 细 L1',
        base: docs['locals']!,
        stroke: _pressed(_walk(9, Vec2(cx - 80, cy + 20), radius: 3, hardness: 0.2), minSize: 0.05),
        lod: 1,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('镜头校正，L1，tile：硬边', () async {
      await scenario(
        '镜头 L1',
        base: withLocals('lens'),
        stroke: _walk(6, Vec2(cx + 60, cy - 80), radius: 20, hardness: 1),
        lod: 1,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('全都有（修饰层、相减的画笔、相交的明亮度范围、锐化、镜头 + 透视 + 旋转 + 裁剪），L0，tile', () async {
      await scenario(
        '全都有 L0',
        base: rich(),
        stroke: _walk(7, Vec2(cx - 40, cy - 20), radius: 14, hardness: 0.5, opacity: 0.8),
        lod: 0,
        checkEvery: 13,
      );
    }, timeout: const Timeout(Duration(minutes: 30)));

    test('全都有，L1，只有基层', () async {
      await scenario(
        '全都有 基层 L1',
        base: rich(),
        stroke: _walk(8, Vec2(cx + 20, cy + 10), radius: 24, hardness: 0.3),
        lod: 1,
        whole: true,
        checkEvery: 13,
      );
    }, timeout: const Timeout(Duration(minutes: 30)));

    test('锐化半径 3（halo 大）、硬边的一笔，L0，tile：补丁要带上锐化带出去的那一圈', () async {
      final d = docs['locals']!;
      await scenario(
        '锐化 L0',
        base: d.copyWith(develop: d.develop.copyWith(sharpenAmount: 100, sharpenRadius: 3)),
        stroke: _walk(24, Vec2(cx - 60, cy - 10), radius: 10, hardness: 1),
        lod: 0,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    // 画笔最小是输出宽度的 0.1%（再除以缩放）：6000 px 宽的图放到最大时落进文档的半径约 0.75 个 C 像素，在粗的层上
    // 是零点几个层像素；压力控制大小时还要小。每帧重画的范围、笔画的外包、覆盖率的区域在这种半径下照样要对
    test('最小的画笔（半径 0.75 个 C 像素），L0，tile', () async {
      final r = await scenario(
        '最小的画笔 L0',
        base: docs['locals']!,
        stroke: _walk(31, Vec2(cx - 110, cy - 20), radius: 0.75, hardness: 0.7),
        lod: 0,
        afterFrames: (s) async {
          expect(s.debugFullTargets, 0);
          expect(s.debugFallbacks, 0);
        },
      );
      expect(r.frames, greaterThan(20));
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('最小的画笔，L2，只有基层（层上 0.19 个像素）', () async {
      await scenario(
        '最小的画笔 基层 L2',
        base: docs['locals']!,
        stroke: _walk(32, Vec2(cx - 80, cy + 30), radius: 0.75, hardness: 0.7),
        lod: 2,
        whole: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('比最小还小（半径 0.3 个 C 像素、压力控制大小到 0.2 倍、擦），透视，L1，tile', () async {
      await scenario(
        '很细的擦 透视 L1',
        base: withLocals('perspective'),
        stroke: _walk(
          33, Vec2(cx - 130, cy - 50), //
          radius: 0.3, hardness: 1, mode: StrokeMode.erase, pressure: const PressureMapping(size: true, minSize: 0.2),
        ),
        lod: 1,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('每 2 块补丁就把底图定一次，结果不变', () async {
      LiveSession.debugSettleAfter = 2;
      await scenario(
        '每 2 块并一次',
        base: withLocals('crop'),
        stroke: _walk(9, Vec2(cx - 30, cy + 20), points: 60),
        lod: 1,
        afterFrames: (s) async => expect(s.debugSettles, greaterThan(5)),
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    // 整层的目标（基层）每攒一批补丁只另存碰到的格子，整张图每帧由「底图 + 格子 + 补丁」拼出来，松手时才整张
    // 另存一次（7b 后半段的 c）。格子缩到 96、每 4 块补丁定一次，让一笔定好几次、碰到好几格
    for (final (name, lod, doc) in [('locals L0', 0, 'locals'), ('全都有 L1', 1, 'rich')]) {
      test('只有基层、按格子定（$name）：一笔定了不止两次，松手时整张另存一次，结果不变', () async {
        LiveSession.debugSettleAfter = 4;
        LiveSession.debugCellEdge = 96;
        final r = await scenario(
          '按格子定 $name',
          base: doc == 'rich' ? rich() : docs[doc]!,
          stroke: _walk(41 + lod, Vec2(cx - 140, cy - 20), points: 110, radius: 16),
          lod: lod,
          whole: true,
          checkEvery: 7,
          afterFrames: (s) async {
            expect(s.debugSettles, greaterThanOrEqualTo(2), reason: '这一笔应当定过至少两次');
            expect(s.debugCellSettles, greaterThan(1), reason: '应当是按格子定的');
            expect(s.debugWholeDetaches, 0, reason: '松手之前不该整张另存');
          },
        );
        expect(r.session.debugWholeDetaches, 1, reason: '松手时整张另存一次');
      }, timeout: const Timeout(Duration(minutes: 30)));
    }

    // 7b 后半段 a 的后续：落笔前缓存里没有整块的已提交覆盖率——会话不在后台画整幅，在笔尖周围备一块（碰到它的
    // 已提交笔画画一次、进缓存），笔画走出这一块时再备下一块。外扩缩到 8、对齐 128，让一笔走出好几块。每一帧手头
    // 的那一块 ≡ 整幅从头画的那一份在这一块上的，每 3 帧 ≡ 冷渲染
    Future<void> blockSameAsFull(int frame, LiveSession s) async {
      final c = await s.debugCompareWithFull();
      if (c != null) expect(c.differing, 0, reason: '第 $frame 帧：笔尖周围的那一块 ${c.valid} 与整幅的那一份不同');
    }

    Future<void> leftBlocks(LiveSession s) async {
      expect(s.debugTipBlocks, greaterThanOrEqualTo(2), reason: '这一笔应当走出过第一块、备过下一块');
      expect(s.debugUsedCoverage.length, greaterThanOrEqualTo(2));
      // 备出来的块、现算检查点时用过的规范层区域和别的组件的覆盖率：会话拿到手（放进缓存）之后，留到会话结束的
      // 那个执行状态里不另留一份——那些图不在缓存的预算里
      expect(s.debugRunLeftovers, 0, reason: '会话的执行状态里还留着备料用过的图');
    }

    for (final (name, lod, whole) in [('tile L0', 0, false), ('基层 L1', 1, true), ('全都有 tile L1', 1, false)]) {
      test('落笔前缓存里没有已提交的覆盖率（$name）：在笔尖周围备一块，走出去再备下一块，每块 ≡ 整幅的，每帧 ≡ 冷渲染', () async {
        LiveSession.debugTipMargin = 8;
        await scenario(
          '笔尖周围的块 $name',
          base: whole || name.startsWith('全都有') ? rich() : docs['locals']!,
          stroke: _walk(51 + lod, Vec2(cx - 60, cy + 10), points: 70, radius: 18, step: 7),
          lod: lod,
          whole: whole,
          checkEvery: 3,
          dropCoverage: true,
          onFrame: blockSameAsFull,
          afterFrames: leftBlocks,
        );
      }, timeout: const Timeout(Duration(minutes: 30)));
    }

    test('晋升不等整幅：松手时只在用过的块上补画这一笔；下一笔落在附近时直接用存回去的块，不再备', () async {
      LiveSession.debugTipMargin = 8;
      final base = docs['locals']!;
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final ids = layer.tiles;
      var doc = base;
      var tiles = await tilesOf(ex, doc, 0, ids);
      // 已提交的覆盖率不在缓存里
      cache.clear();
      try {
        final s1 = _walk(61, Vec2(cx - 40, cy), points: 30, radius: 14).copyWith(id: const NodeId('s_live1'));
        // 第二笔从第一笔走到的地方附近起笔，只走几步：落在第一笔用过的块里
        final end = s1.points[s1.points.length - 1];
        final s2 = _walk(62, Vec2(end.x, end.y), points: 6, step: 2, radius: 10).copyWith(id: const NodeId('s_live2'));
        for (final (k, stroke) in [(1, s1), (2, s2)]) {
          final session = await ex.beginLive(req(doc, 0), apply: _into(), targets: [
            for (final id in ids) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
          ]);
          for (var have = 3; have <= stroke.points.length; have += 3) {
            (await session.update(_prefix(stroke, have)))?.dispose();
          }
          (await session.update(stroke))?.dispose();
          if (k == 1) {
            expect(session.debugTipBlocks, greaterThan(0), reason: '第一笔：缓存里没有，应当在笔尖周围备过');
          } else {
            expect(session.debugTipBlocks, 0, reason: '第二笔：上一笔存回去的块应当直接命中');
            expect(session.debugCoverageHits, greaterThan(0));
          }
          final regions = ex.debugCoverageRegionsDrawn, strokes = ex.debugStrokesDrawn;
          final fin = _committed(stroke);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          final dr = ex.debugCoverageRegionsDrawn - regions, ds = ex.debugStrokesDrawn - strokes;
          // 每块只补画了这一笔（整幅从头画的话一块里就是这个组件全部的笔画）
          expect(ds, dr, reason: '第 $k 笔：存回去时每块只该补画这一笔');
          expect(dr, lessThanOrEqualTo(session.debugUsedCoverage.length));
          promo.dispose();
          doc = _into()(doc, fin);
          for (final t in tiles.values) {
            t.image.dispose();
          }
          tiles = await tilesOf(ex, doc, 0, ids);
        }
        final got = {for (final id in ids) layer.rectOf(id): await _pixels(tiles[id]!.image)};
        expectSame(got, await cold(doc, 0, got.keys), '两笔之后');
      } finally {
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('笔画伸到目标之外（目标只是一部分 tile）：目标上的画面照样 ≡ 冷渲染', () async {
      await scenario(
        '伸出目标',
        base: docs['locals']!,
        stroke: _walk(10, Vec2(cx - 20, cy - 10), points: 120, step: 9, radius: 18),
        lod: 0,
        // 中间的 2×2 个 tile
        ids: (layer) => [for (final t in layer.tiles) if (t.ix >= 2 && t.ix <= 3 && t.iy >= 1 && t.iy <= 2) t],
      );
    }, timeout: const Timeout(Duration(minutes: 20)));
  });

  group('来回涂 1500 个点：接着折好的部分画，途中 ≡ 冷渲染，松手后命中、≡ 冷渲染', () {
    for (final (name, lod, whole, edge) in [
      ('L0，tile', 0, false, null), ('L0，tile，折好的图格子 64', 0, false, 64.0), ('L2，只有基层', 2, true, null), //
    ]) {
      test(name, () async {
        StrokeFold.debugCellEdge = edge;
        var kept = 0;
        await scenario(
          '来回涂 $name',
          base: docs['locals']!,
          stroke: _scrub(31),
          lod: lod,
          whole: whole,
          checkEvery: 50,
          onFrame: (_, s) async => kept = math.max(kept, s.debugFoldImages),
        );
        expect(kept, greaterThan(edge == null ? 0 : 1), reason: '$name：没有折过');
      }, timeout: const Timeout(Duration(minutes: 20)));
    }

    for (final (name, base, put, lod, whole) in [
      ('仿制，L0，tile', docs['develop']!, _clone(const Vec2(90, -50)), 0, false),
      ('仿制，L1，只有基层，折好的图格子 64', docs['develop']!, _clone(const Vec2(90, -50)), 1, true),
      (
        '历史画笔，L0，tile',
        docs['retouch']!.copyWith(develop: docs['develop']!.develop),
        _history(const NodeId('h_before'), null),
        0,
        false,
      ),
    ]) {
      test(name, () async {
        StrokeFold.debugCellEdge = whole ? 64 : null;
        var kept = 0;
        await scenario(
          '来回涂 $name',
          base: base,
          stroke: _scrub(35),
          apply: put,
          lod: lod,
          whole: whole,
          checkEvery: 50,
          retouch: true,
          onFrame: (_, s) async => kept = math.max(kept, s.debugFoldImages),
        );
        expect(kept, greaterThan(whole ? 1 : 0), reason: '$name：没有折过');
      }, timeout: const Timeout(Duration(minutes: 20)));
    }

    test('手头的已提交覆盖率是笔尖周围的一块，途中换了几块，L0，tile', () async {
      LiveSession.debugTipMargin = 8;
      var kept = 0;
      var blocks = 0;
      await scenario(
        '来回涂，换已提交的块',
        base: docs['locals']!,
        stroke: _scrub(32, within: ui.Rect.fromLTWH(cx - 150, cy - 60, 300, 120)),
        lod: 0,
        checkEvery: 50,
        dropCoverage: true,
        onFrame: (_, s) async {
          kept = math.max(kept, s.debugFoldImages);
          blocks = s.debugTipBlocks;
        },
      );
      expect(kept, greaterThan(0));
      expect(blocks, greaterThan(1), reason: '没有换过块');
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('途中换视口：另开的会话第一帧就补上已经画的 750 个点，结果仍 ≡ 冷渲染', () async {
      final base = withLocals('crop');
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final stroke = _scrub(33);
      var have = 0;
      try {
        for (final (lod, until) in [(0, 750), (1, 1500)]) {
          final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
          final tiles = await tilesOf(ex, base, lod, layer.tiles);
          final rects = [for (final id in layer.tiles) layer.rectOf(id)];
          final screen = _Screen({for (final id in layer.tiles) layer.rectOf(id): tiles[id]!.image});
          final session = await ex.beginLive(req(base, lod), apply: _into(), targets: [
            for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
          ]);
          try {
            var frame = 0;
            while (have < until) {
              have += 3;
              screen.show(await session.update(_prefix(stroke, have)));
              if (frame++ % 60 != 0 && have != until) continue;
              expectSame(
                await screen.pixels(),
                await cold(_into()(base, _prefix(stroke, have)), lod, rects),
                'L$lod，前 $have 个点',
              );
            }
            expect(session.debugFoldImages, greaterThan(0));
            if (until < 1500) continue;
            final promo = await session.commit(_committed(stroke));
            await promo.coverageStored;
            promo.dispose();
          } finally {
            session.cancel();
            screen.dispose();
          }
        }
      } finally {
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));
  });

  // 画笔组件带颜色门（自动蒙版）。`scenario` 另核对松手之后不再读回、不再取参照色
  group('带颜色门的画笔组件：途中 ≡ 前缀的冷渲染，最后一帧 ≡ 提交后，晋升之后全部命中', () {
    setUp(() => DocGraphBuilder.debugAutoMask = true);
    EditDocument retouched({bool denoise = false}) => docs['retouch']!.copyWith(
      develop: denoise ? docs['locals']!.develop.copyWith(denoiseLuma: 40, denoiseColor: 40) : docs['locals']!.develop,
      locals: docs['locals']!.locals,
    );

    for (final (name, base, lod, whole, stroke) in [
      ('没有几何，L0，tile：画', docs['locals']!, 0, false, _walk(201, Vec2(cx - 120, cy - 30), radius: 24)),
      (
        '没有几何，L1，tile：擦、不透明度 0.6、软边',
        docs['locals']!,
        1,
        false,
        _walk(202, Vec2(cx - 150, cy - 50), radius: 30, hardness: 0.15, opacity: 0.6, mode: StrokeMode.erase),
      ),
      (
        '旋转 + 拉直 + 裁剪，L1，只有基层：压力控制大小',
        withLocals('crop'),
        1,
        true,
        _walk(203, Vec2(cx - 60, cy + 20), radius: 28, pressure: const PressureMapping(size: true)),
      ),
      (
        '相减的画笔和相交的明亮度范围、镜头 + 透视 + 旋转 + 裁剪，L0，tile：流量 0.3',
        rich(),
        0,
        false,
        _walk(204, Vec2(cx - 40, cy - 30), radius: 26, flow: 0.3),
      ),
      ('有修饰笔画，L0，tile：画到图的边上', retouched(), 0, false, _walk(205, const Vec2(40, 30), radius: 30, step: 8)),
      ('有修饰笔画、带降噪，L1，tile', retouched(denoise: true), 1, false, _walk(206, Vec2(cx + 60, cy), radius: 24)),
      (
        '点一下，L0，tile',
        docs['locals']!,
        0,
        false,
        _walk(207, Vec2(cx + 30, cy + 40), points: 1, radius: 34, hardness: 0.4),
      ),
    ]) {
      test(name, () async {
        await scenario(name, base: withAutoMask(base), stroke: stroke, lod: lod, whole: whole);
      }, timeout: const Timeout(Duration(minutes: 20)));
    }

    for (final (name, lod, edge) in [('L0，折好的图格子 64', 0, 64.0), ('L2', 2, null)]) {
      test('来回涂 500 个点（$name）', () async {
        StrokeFold.debugCellEdge = edge;
        var kept = 0;
        await scenario(
          '来回涂 $name',
          base: withAutoMask(docs['locals']!),
          stroke: _prefix(_scrub(211, radius: 26), 500),
          lod: lod,
          whole: lod == 2,
          checkEvery: 30,
          onFrame: (_, s) async => kept = math.max(kept, s.debugFoldImages),
        );
        expect(kept, greaterThan(edge == null ? 0 : 1), reason: '$name：没有折过');
      }, timeout: const Timeout(Duration(minutes: 20)));
    }

    test('落笔前缓存里没有已提交的覆盖率：在笔尖周围备块、走出去再备，每块 ≡ 整幅的，L1，tile', () async {
      LiveSession.debugTipMargin = 8;
      await scenario(
        '笔尖周围的块',
        base: withAutoMask(rich()),
        stroke: _walk(52, Vec2(cx - 60, cy + 10), points: 70, radius: 24, step: 7),
        lod: 1,
        checkEvery: 3,
        dropCoverage: true,
        onFrame: (frame, s) async {
          final c = await s.debugCompareWithFull();
          if (c != null) expect(c.differing, 0, reason: '第 $frame 帧：${c.valid} 与整幅的不同');
        },
        afterFrames: (s) async {
          expect(s.debugTipBlocks, greaterThanOrEqualTo(2));
          expect(s.debugRunLeftovers, 0, reason: '会话的执行状态里还留着备料用过的图');
        },
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('备好的导向图不够大时扩开（目标只有一个 tile，范围故意留得不够），L0', () async {
      LiveSession.debugReadMargin = -60;
      StrokeFold.debugCellEdge = 64;
      var kept = 0;
      await scenario(
        '导向图扩开',
        base: withAutoMask(docs['locals']!),
        // 先在备好的范围里来回涂，再走出去
        stroke: _walk(213, const Vec2(320, 256), points: 420, step: 7, radius: 16, within: const ui.Rect.fromLTRB(300, 225, 345, 385)),
        lod: 0,
        checkEvery: 20,
        ids: (layer) => [for (final t in layer.tiles) if (t.ix == 2 && t.iy >= 1 && t.iy <= 2) t],
        onFrame: (_, s) async => kept = math.max(kept, s.debugFoldImages),
        afterFrames: (s) async => expect(s.debugGuideExtends, greaterThan(0)),
      );
      expect(kept, greaterThan(1));
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('空的画笔组件第一次有笔画，L1，tile', () async {
      await scenario(
        '第一笔',
        base: docs['develop']!.copyWith(
          locals: [
            localOf('l_brush', const [
              BrushComponent(id: _comp, refine: EdgeRefine(tolerance: 0.2, edgeStrength: 0.5)),
            ], const {'exposure': 0.7}),
          ],
        ),
        stroke: _walk(214, Vec2(cx - 80, cy - 20), radius: 26),
        lod: 1,
        expectRebase: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    /// 把 [stroke] 的前缀喂给 [s]，最后喂整笔；[shown] 接画面
    Future<void> feed(LiveSession s, Stroke stroke, _Screen shown, {int step = 4}) async {
      for (var n = step; n < stroke.points.length; n += step) {
        shown.show(await s.update(_prefix(stroke, n)));
      }
      shown.show(await s.update(stroke));
    }

    /// 缓存里参照色取的那几层都换成别的内容的
    void evictRefLevels(TileCache cache) {
      for (var i = 1; i <= TileCache.refLevelsKept; i++) {
        cache.putRefLevelBytes(-i, Uint8List(0));
      }
    }

    test('连着画三笔：参照色取的那一层只读回一次，松手时它已经被淘汰了也不再读；每个点只取一次参照色；松手之后不执行任何节点', () async {
      final base = withAutoMask(docs['locals']!);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      var doc = base;
      try {
        (await ex.render(req(doc, 1))).dispose();
        await ex.prewarmCoverage(req(doc, 1), layer.tiles, _local);
        final refPoints = ex.debugRefPoints;
        var points = 0;
        for (var k = 0; k < 3; k++) {
          final stroke = _walk(221 + k, Vec2(cx - 80 + 60 * k, cy), points: 40, radius: 24).copyWith(id: NodeId('s_$k'));
          points += stroke.points.length;
          final screen = _Screen({layer.bounds: (await ex.render(req(doc, 1))).image});
          final session = await ex.beginLive(
            req(doc, 1),
            apply: _into(),
            targets: [LiveTarget(layer.bounds, image: screen.targets[layer.bounds])],
          );
          try {
            if (k == 0) await session.prepareAhead();
            expect(session.readyToStart, isTrue, reason: '第 $k 笔');
            await feed(session, stroke, screen);
            if (k == 2) evictRefLevels(cache);
            final fin = _committed(stroke);
            final promo = await session.commit(fin);
            await promo.coverageStored;
            promo.dispose();
            doc = _into()(doc, fin);
            final runs = Map.of(ex.debugNodeRuns);
            final res = await ex.render(req(doc, 1));
            expect(ex.debugNodeRuns, runs, reason: '第 $k 笔');
            expectSame({layer.bounds: await _pixels(res.image)}, await cold(doc, 1, [layer.bounds]), '第 $k 笔之后');
            res.dispose();
          } finally {
            session.cancel();
            screen.dispose();
          }
        }
        expect(ex.debugRefLevelReads, 1);
        expect(ex.debugRefPoints - refPoints, points);
      } finally {
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('缓存里另一组门的已提交覆盖率不拿来用：容差改过；修饰改了一笔在块外面的参照色', () async {
      final base = docs['develop']!.copyWith(
        locals: [
          localOf('l_brush', [
            BrushComponent(
              id: _comp,
              strokes: [strokeOf('s_long', [Vec2(60, cy), Vec2(kW - 60, cy + 20)], radius: 45, hardness: 0.5)],
            ),
          ], const {'exposure': 0.9}),
        ],
      );
      // 仿制盖住那一笔的起点，离看的那个 tile 远
      final moved = _clone(const Vec2(250, 150))(base, strokeOf('s_c', [Vec2(60, cy), Vec2(80, cy)], radius: 30));
      for (final (name, from, to) in [
        ('容差', withAutoMask(base, tolerance: 0.5), withAutoMask(base, tolerance: 0.08)),
        ('参照色', withAutoMask(base, tolerance: 0.12), withAutoMask(moved, tolerance: 0.12)),
      ]) {
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final layer = DocRenderExecutor.outputLayer(from, DocPurpose.viewport, 0);
        final ids = [for (final t in layer.tiles) if (t.ix == 1 && t.iy == 1) t];
        final rects = [for (final id in ids) layer.rectOf(id)];
        final want = await cold(to, 0, rects);
        expect(listEquals(want[rects.single], (await cold(from, 0, rects))[rects.single]), isFalse, reason: name);
        try {
          for (final t in (await tilesOf(ex, from, 0, ids)).values) {
            t.image.dispose();
          }
          final screen = _Screen({for (final r in rects) r: null});
          final session = await ex.beginLive(req(to, 0), apply: _into(), targets: [for (final r in rects) LiveTarget(r)]);
          final stroke = _walk(231, Vec2(190, cy - 60), points: 12, radius: 14, within: const ui.Rect.fromLTWH(140, 150, 100, 90));
          try {
            screen.show(await session.update(stroke));
            expectSame(await screen.pixels(), await cold(_into()(to, stroke), 0, rects), name);
          } finally {
            session.cancel();
            screen.dispose();
          }
        } finally {
          cache.clear();
        }
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('降噪按全尺寸的块算、导向图跨着几块：备过一次之后再开会话就是备好的，备的时候不重新降噪，L1', () async {
      DocRenderExecutor.debugSourceBlock = 256;
      addTearDown(() => DocRenderExecutor.debugSourceBlock = null);
      final plain = withAutoMask(docs['locals']!);
      final base = plain.copyWith(develop: plain.develop.copyWith(denoiseLuma: 50, denoiseColor: 50));
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final screen = _Screen({layer.bounds: (await ex.render(req(base, 1))).image});
      Future<LiveSession> open() => ex.beginLive(
        req(base, 1),
        apply: _into(),
        targets: [LiveTarget(layer.bounds, image: screen.targets[layer.bounds])],
      );
      try {
        final blocks = ex.debugFullDenoiseBlocks;
        expect(blocks, greaterThan(1));
        final first = await open();
        await first.prepareAhead();
        expect(first.readyToStart, isTrue);
        first.cancel();
        expect(ex.debugFullDenoiseBlocks, blocks);
        final session = await open();
        try {
          expect(session.readyToStart, isTrue);
          final stroke = _walk(232, Vec2(cx - 60, cy), points: 30, radius: 26);
          await feed(session, stroke, screen);
          expectSame(await screen.pixels(), await cold(_into()(base, stroke), 1, [layer.bounds]), '最后一帧');
        } finally {
          session.cancel();
        }
      } finally {
        screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('放弃：缓存里的条目数不变，没有活着的图句柄', () async {
      final base = withAutoMask(withLocals('crop'));
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = await tilesOf(ex, base, 1, layer.tiles);
      final stroke = _walk(234, Vec2(cx - 60, cy), points: 60, radius: 22);
      Future<LiveSession> open() => ex.beginLive(req(base, 1), apply: _into(), targets: [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ]);
      // 先开一次、放弃：进程里共用的东西（占位图……）不算泄漏
      (await open()).cancel();
      final entries = cache.length, bytes = cache.bytes;
      final live = LiveImages();
      try {
        final session = await open();
        for (var n = 4; n <= 40; n += 4) {
          (await session.update(_prefix(stroke, n)))?.dispose();
        }
        // 一次更新还在途中
        final last = session.update(stroke);
        session.cancel();
        (await last)?.dispose();
        expect(DocRenderExecutor.debugLiveSessions, 0);
        expect((cache.length, cache.bytes), (entries, bytes));
        await live.settle();
        expect(live.count, 0, reason: live.describe());
      } finally {
        live.stop();
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('参照色取的那一层被淘汰了：不算备好；备好之后第一帧就是真实结果', () async {
      final base = withAutoMask(docs['locals']!);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final screen = _Screen({layer.bounds: (await ex.render(req(base, 1))).image});
      try {
        evictRefLevels(cache);
        final session = await ex.beginLive(
          req(base, 1),
          apply: _into(),
          targets: [LiveTarget(layer.bounds, image: screen.targets[layer.bounds])],
        );
        final stroke = _walk(233, Vec2(cx - 60, cy), points: 30, radius: 26);
        try {
          LiveSession.debugWaitForCoverage = false;
          expect(session.readyToStart, isFalse);
          expect((await session.update(_prefix(stroke, 2)))?.pending, isTrue);
          await session.prepareAhead();
          expect(session.readyToStart, isTrue);
          final o = await session.update(_prefix(stroke, 5));
          expect(o?.pending ?? false, isFalse);
          screen.show(o);
          expectSame(
            await screen.pixels(),
            await cold(_into()(base, _prefix(stroke, 5)), 1, [layer.bounds]),
            '备好之后的第一帧',
          );
        } finally {
          session.cancel();
        }
      } finally {
        screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  // 文档里有带颜色门的画笔组件时的修饰笔画：没有写到那些笔画附近的照常；写到了，会话抛 `LiveGateTouched`
  group('文档里有带颜色门的画笔组件时的修饰笔画', () {
    setUp(() => DocGraphBuilder.debugAutoMask = true);
    // 样例的画笔笔画都在 x < 550 的地方
    const free = ui.Rect.fromLTRB(590, 60, 735, 450);
    EditDocument gated({bool snapshot = false}) =>
        withAutoMask(docs['locals']!).copyWith(snapshots: snapshot ? docs['retouch']!.snapshots : null);

    for (final (name, put, lod, whole) in [
      ('仿制，L0，tile', _clone(const Vec2(-160, 40)), 0, false),
      ('仿制，L1，只有基层', _clone(const Vec2(-160, 40)), 1, true),
      ('修复，L1，tile', _heal(const Vec2(-120, 30)), 1, false),
      ('历史画笔，L0，tile', _history(const NodeId('h_before'), null), 0, false),
    ]) {
      test('碰不到带门的笔画：途中 ≡ 前缀的冷渲染，照常晋升，下一笔不用备（$name）', () async {
        await scenario(
          name,
          base: name.startsWith('历史') ? _clone(const Vec2(-200, 0))(gated(snapshot: true), strokeOf('s_c0', const [Vec2(660, 200), Vec2(680, 330)], radius: 25)) : gated(),
          stroke: _walk(251, const Vec2(660, 220), points: 60, radius: 14, within: free),
          apply: put,
          lod: lod,
          whole: whole,
          retouch: true,
        );
      }, timeout: const Timeout(Duration(minutes: 20)));
    }

    Future<({LiveSession session, _Screen screen, List<TileRect> rects})> open(
      DocRenderExecutor ex,
      EditDocument base,
      LiveStrokeApply put,
    ) async {
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final tiles = await tilesOf(ex, base, 0, layer.tiles);
      final screen = _Screen({for (final id in layer.tiles) layer.rectOf(id): tiles[id]!.image});
      final session = await ex.beginLive(req(base, 0), apply: put, targets: [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ]);
      return (session: session, screen: screen, rects: screen.targets.keys.toList());
    }

    test('画到一半碰到：碰到之前每帧 ≡ 冷渲染，碰到时抛 LiveGateTouched；没有东西进缓存', () async {
      final base = gated();
      // 从空的地方往左画进带门的笔画
      final stroke = strokeOf('s_live', [for (var i = 0; i < 40; i++) Vec2(690 - 6.0 * i, 200)], radius: 12);
      for (final put in [_clone(const Vec2(0, 60)), _heal(const Vec2(0, 60))]) {
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final v = await open(ex, base, put);
        try {
          var n = 0, shown = 0;
          final entries = cache.length;
          await expectLater(() async {
            while (n < 40) {
              n += 4;
              v.screen.show(await v.session.update(_prefix(stroke, n)));
              shown = n;
              expectSame(await v.screen.pixels(), await cold(put(base, _prefix(stroke, n)), 0, v.rects), '前 $n 个点');
            }
          }(), throwsA(isA<LiveGateTouched>()));
          expect(shown, inInclusiveRange(12, 28));
          v.session.cancel();
          expect(cache.length, entries);
        } finally {
          v.session.cancel();
          v.screen.dispose();
          cache.clear();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('一落笔就碰到：盖住带门的笔画的一个点；写到图的边上，而带门的笔画在边外面', () async {
      final outside = docs['develop']!.copyWith(
        locals: [
          localOf('l_brush', [
            BrushComponent(id: _comp, strokes: [strokeOf('s_out', const [Vec2(kW + 60, 100), Vec2(kW + 60, 200)], radius: 30)]),
          ], const {'exposure': 0.9}),
        ],
      );
      for (final (name, base, at) in [
        ('一个点', gated(), Vec2(cx + 120, cy - 40)),
        ('边外面', withAutoMask(outside), const Vec2(kW - 6, 150)),
      ]) {
        final cache = newCache();
        final v = await open(DocRenderExecutor(shaders, cache: cache), base, _clone(const Vec2(-60, 90)));
        try {
          await expectLater(
            v.session.update(strokeOf('s_live', [at], radius: 8)),
            throwsA(isA<LiveGateTouched>()),
            reason: name,
          );
        } finally {
          v.session.cancel();
          v.screen.dispose();
          cache.clear();
        }
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('逐帧的判断漏掉时：参照色变了，松手不晋升，缓存里没有错的图', () async {
      LiveSession.debugGateReach = -100000;
      addTearDown(() => LiveSession.debugGateReach = null);
      final base = gated();
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final put = _clone(const Vec2(-60, 90));
      final v = await open(ex, base, put);
      final stroke = strokeOf('s_live', [Vec2(cx + 120, cy - 40)], radius: 8);
      try {
        (await v.session.update(stroke))?.dispose();
        final promo = await v.session.commit(stroke);
        expect(promo.promoted, isFalse);
        await promo.coverageStored;
        promo.dispose();
        final after = put(base, stroke);
        final tiles = await tilesOf(ex, after, 0, DocRenderExecutor.outputLayer(after, DocPurpose.viewport, 0).tiles);
        final layer = DocRenderExecutor.outputLayer(after, DocPurpose.viewport, 0);
        final got = {for (final e in tiles.entries) layer.rectOf(e.key): await _pixels(e.value.image)};
        for (final t in tiles.values) {
          t.image.dispose();
        }
        expectSame(got, await cold(after, 0, got.keys), '松手之后');
      } finally {
        v.session.cancel();
        v.screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('渲染图的结构因为这一笔而变', () {
    /// 局部调整已经调了效果、画笔组件还是空的：第一笔让它进渲染图（调色的抖动也跟着变）
    EditDocument emptyBrush({Map<String, double> params = const {'exposure': 0.7}}) => docs['develop']!.copyWith(
      locals: [localOf('l_brush', const [BrushComponent(id: _comp)], params)],
    );

    test('空的画笔组件第一次有笔画：第一帧整块重画各个目标，之后照常', () async {
      await scenario(
        '第一笔',
        base: emptyBrush(),
        stroke: _walk(11, Vec2(cx - 80, cy - 20)),
        lod: 1,
        expectRebase: true,
        afterFrames: (s) async {
          expect(s.debugFullTargets, 6, reason: 'L1 的 6 个 tile 各整块画一次');
          expect(s.debugPatches, greaterThan(10), reason: '第一帧之后是补丁');
        },
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('这一笔新建一个画笔组件（局部调整原来只有渐变）', () async {
      final base = docs['develop']!.copyWith(locals: [docs['locals']!.locals[1]]);
      const comp = NodeId('c_new');
      await scenario(
        '新建组件',
        base: base,
        stroke: _walk(12, Vec2(cx - 60, cy + 30)),
        lod: 1,
        apply: (d, s) => d.updateLocal(
          const NodeId('l_grad'),
          (l) => l.addComponent(BrushComponent(id: comp, strokes: [s])),
        ),
        expectRebase: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('落笔之前备好底图：第一帧只画补丁，pass 数和画进已经有笔画的局部调整一样；每一帧 ≡ 冷渲染', () async {
      final passes = <int>[];
      for (final fresh in [true, false]) {
        // 还没有笔画的，和画过一笔、检查点都备好的
        final base = fresh ? emptyBrush() : _into()(emptyBrush(), _walk(19, Vec2(cx - 300, cy - 200), points: 3));
        final stroke = _walk(11, Vec2(cx - 80, cy - 20));
        var before = 0;
        await scenario(
          '备好底图（$fresh）',
          base: base,
          stroke: stroke,
          lod: 1,
          expectRebase: fresh,
          beforeFrames: (s) async {
            await s.prepareAhead();
            expect(s.lacksUnderlays, fresh);
            if (!fresh) await s.prepare(stroke);
            expect(s.readyToStart, isTrue, reason: '「备好」不看底图');
            await s.prepareUnderlays();
            expect(s.lacksUnderlays, isFalse);
            expect(s.debugFullTargets, fresh ? 6 : 0);
            before = debugPassCount;
          },
          onFrame: (frame, s) async {
            if (frame == 1) passes.add(debugPassCount - before);
          },
          afterFrames: (s) async => expect(s.debugFullTargets, fresh ? 6 : 0, reason: '第一帧没有整块重画'),
        );
      }
      expect(passes[0], passes[1]);
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('落笔之前备好底图：整层的一张目标，按格子定', () async {
      LiveSession.debugSettleAfter = 4;
      LiveSession.debugCellEdge = 96;
      await scenario(
        '整层',
        base: emptyBrush(),
        stroke: _walk(11, Vec2(cx - 80, cy - 20)),
        lod: 1,
        whole: true,
        expectRebase: true,
        beforeFrames: (s) async {
          await s.prepareAhead();
          await s.prepareUnderlays();
        },
        afterFrames: (s) async {
          expect(s.debugFullTargets, 1);
          expect(s.debugCellSettles, greaterThan(1));
        },
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('底图只备了一半就落笔：没备的在第一帧里画，每个目标只画一次', () async {
      await scenario(
        '一半',
        base: emptyBrush(),
        stroke: _walk(11, Vec2(cx - 80, cy - 20)),
        lod: 1,
        expectRebase: true,
        beforeFrames: (s) async {
          await s.prepareAhead();
          await s.prepareUnderlays(stop: () => s.debugFullTargets == 2);
          expect(s.debugFullTargets, 2);
          expect(s.lacksUnderlays, isTrue);
        },
        onFrame: (frame, s) async {
          if (frame == 1) expect(s.debugFullTargets, 6);
        },
        afterFrames: (s) async => expect(s.debugFullTargets, 6),
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    /// 开始备底图，走到第一个目标画了一半的时候（一个目标里只有微任务）
    Future<({Future<void> done})> midUnderlay(LiveSession s) async {
      final before = debugPassCount;
      final done = s.prepareUnderlays();
      for (var i = 0; i < 1000 && debugPassCount == before; i++) {
        await null;
      }
      expect(debugPassCount, greaterThan(before));
      expect(s.debugFullTargets, 0, reason: '第一个目标还没有画完');
      return (done: done);
    }

    test('正在画一个目标的底图时落笔：等它画完，别的不再在后台画', () async {
      addTearDown(() => LiveSession.debugBeforeRender = null);
      late Future<void> drawing;
      await scenario(
        '画着时落笔',
        base: emptyBrush(),
        stroke: _walk(11, Vec2(cx - 80, cy - 20)),
        lod: 1,
        expectRebase: true,
        beforeFrames: (s) async {
          await s.prepareAhead();
          drawing = (await midUnderlay(s)).done;
          // 第一帧开始画之前停一下：后台的那一边要是还想画，这时就画了
          LiveSession.debugBeforeRender = () => Future<void>.delayed(const Duration(milliseconds: 20));
        },
        onFrame: (frame, s) async {
          if (frame == 1) await drawing;
          expect(s.debugFullTargets, 6, reason: '每个目标正好一次');
        },
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('底图备到一半会话结束、备底图时出错：图都放掉，出错的由第一帧画', () async {
      final base = emptyBrush();
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final rects = [for (final id in layer.tiles) layer.rectOf(id)];
      final stroke = _walk(11, Vec2(cx - 80, cy - 20), points: 8);
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      for (final fails in [false, true]) {
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        // 先开一次、放弃：进程里共用的东西不算
        (await ex.beginLive(req(base, 1), apply: _into(), targets: const [])).cancel();
        final live = LiveImages(traces: true);
        final screen = _Screen({for (final r in rects) r: null});
        try {
          final session = await ex.beginLive(
            req(base, 1),
            apply: _into(),
            targets: [for (final r in rects) LiveTarget(r)],
          );
          expect(session.needsPrepare, isTrue);
          await session.prepareUnderlays();
          expect(session.debugFullTargets, 0, reason: '检查点还没备齐：不画');
          await session.prepareAhead();
          if (fails) {
            DocRenderExecutor.debugStepDelay = () async => throw StateError('备底图出错');
            await session.prepareUnderlays();
            DocRenderExecutor.debugStepDelay = null;
            expect(session.debugFullTargets, 0);
            screen.show(await session.update(stroke));
            expect(session.debugFullTargets, 6);
            expectSame(await screen.pixels(), await cold(_into()(base, stroke), 1, rects), '出错之后的第一帧');
            session.cancel();
          } else {
            final drawing = (await midUnderlay(session)).done;
            session.cancel();
            await drawing;
            expect(session.debugFullTargets, 1, reason: '在画的那一个画完就停');
          }
          expect(DocRenderExecutor.debugLiveSessions, 0);
          screen.dispose();
          cache.clear();
          await live.settle();
          expect(live.count, 0, reason: '$fails：${live.describe()}');
        } finally {
          live.stop();
          cache.clear();
        }
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('这一笔还没碰到画面：第一次更新照样交出换了底的各个目标，备没备底图一样', () async {
      final base = emptyBrush();
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final rects = [for (final id in layer.tiles) layer.rectOf(id)];
      final outside = _walk(11, const Vec2(-900, -900), points: 4, radius: 5);
      final want = await cold(_into()(base, outside), 1, rects);
      for (final prepared in [false, true]) {
        final cache = newCache();
        final session = await DocRenderExecutor(shaders, cache: cache).beginLive(
          req(base, 1),
          apply: _into(),
          targets: [for (final r in rects) LiveTarget(r)],
        );
        final screen = _Screen({for (final r in rects) r: null});
        try {
          await session.prepareAhead();
          if (prepared) await session.prepareUnderlays();
          screen.show(await session.update(outside));
          expectSame(await screen.pixels(), want, '画面外的一笔（备过：$prepared）');
          expect(await session.update(outside), isNull, reason: '没有新的点');
        } finally {
          session.cancel();
          screen.dispose();
          cache.clear();
        }
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('效果是中性的局部调整：这一笔不影响画面，不出补丁，提交后的键不变', () async {
      final base = emptyBrush(params: const {});
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = await tilesOf(ex, base, 1, layer.tiles);
      final session = await ex.beginLive(
        req(base, 1),
        apply: _into(),
        targets: [for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key)],
      );
      try {
        expect(session.affects, isFalse);
        final stroke = _walk(13, Vec2(cx, cy), points: 20);
        expect(await session.update(_prefix(stroke, 5)), isNull);
        expect(await session.update(stroke), isNull);
        final promo = await session.commit(_committed(stroke));
        expect(promo.finals, isEmpty);
        final after = await tilesOf(ex, _into()(base, stroke), 1, layer.tiles);
        for (final id in layer.tiles) {
          expect(after[id]!.key, tiles[id]!.key, reason: '中性的局部调整不在渲染图里：键不变');
          after[id]!.image.dispose();
        }
      } finally {
        session.cancel();
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
    });
  });

  group('蒙版提示（maskView）的会话', () {
    Future<void> maskScenario(
      String name,
      EditDocument base,
      Stroke stroke,
      int lod, {
      bool expectRebase = false,
      void Function(LiveSession s)? afterCommit,
      bool dropCoverage = false,
      Future<void> Function(int frame, LiveSession s)? onFrame,
      int checkEvery = 8,
    }) async {
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.maskView, lod).bounds;
      final first = await ex.render(req(base, lod, mask: _local));
      final screen = _Screen({layer: first.image});
      if (dropCoverage) cache.clear();
      final session = await ex.beginLive(
        req(base, lod, mask: _local),
        apply: _into(),
        targets: [LiveTarget(layer, image: first.image)],
      );
      try {
        expect(session.affects, isTrue);
        expect(session.rebases, expectRebase);
        final n = stroke.points.length;
        final r = math.Random(3);
        var have = 0, frame = 0;
        while (have < n) {
          have = math.min(n, have + 1 + r.nextInt(5));
          screen.show(await session.update(_prefix(stroke, have)));
          await onFrame?.call(frame + 1, session);
          if (++frame % checkEvery == 0 || have == n) {
            expectSame(
              await screen.pixels(),
              await cold(_into()(base, _prefix(stroke, have)), lod, [layer], mask: _local),
              '$name，第 $frame 帧',
            );
          }
        }
        final fin = _committed(stroke);
        final promo = await session.commit(fin);
        await promo.coverageStored;
        afterCommit?.call(session);
        final committed = _into()(base, fin);
        final before = Map.of(ex.debugNodeRuns);
        final res = await ex.render(req(committed, lod, mask: _local));
        expect(ex.debugNodeRuns, before, reason: '$name：晋升之后蒙版提示直接命中');
        expectSame({layer: await _pixels(res.image)}, await cold(committed, lod, [layer], mask: _local), '$name，晋升之后');
        res.dispose();
        promo.dispose();
      } finally {
        session.cancel();
        screen.dispose();
        cache.clear();
      }
    }

    test('带画笔的局部调整，L1：每帧 ≡ 冷渲染的蒙版，晋升之后命中', () async {
      await maskScenario('蒙版 L1', withLocals('crop'), _walk(14, Vec2(cx - 70, cy - 10), radius: 20, hardness: 0.4), 1);
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('效果是中性的、画笔组件还是空的（新建之后先画蒙版）：蒙版提示照样逐帧出', () async {
      final base = docs['develop']!.copyWith(
        locals: [localOf('l_brush', const [BrushComponent(id: _comp)], const {})],
      );
      await maskScenario('中性的蒙版 L2', base, _walk(15, Vec2(cx - 90, cy + 20), radius: 28), 2);
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('蒙版提示的整图按格子定（格子 96、每 4 块补丁定一次），L0', () async {
      LiveSession.debugSettleAfter = 4;
      LiveSession.debugCellEdge = 96;
      await maskScenario(
        '按格子定的蒙版 L0',
        withLocals('crop'),
        _walk(17, Vec2(cx - 120, cy - 10), points: 110, radius: 16),
        0,
        afterCommit: (s) {
          expect(s.debugSettles, greaterThanOrEqualTo(2));
          expect(s.debugCellSettles, greaterThan(1));
          expect(s.debugWholeDetaches, 1);
        },
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('落笔前缓存里没有已提交的覆盖率：蒙版提示的会话同样在笔尖周围备块、走出去再备，每块 ≡ 整幅的，L1', () async {
      LiveSession.debugTipMargin = 8;
      await maskScenario(
        '蒙版 笔尖周围的块 L1',
        withLocals('crop'),
        _walk(18, Vec2(cx - 70, cy - 10), points: 60, radius: 20, step: 7),
        1,
        dropCoverage: true,
        onFrame: (frame, s) async {
          final c = await s.debugCompareWithFull();
          if (c != null) expect(c.differing, 0, reason: '第 $frame 帧：${c.valid} 与整幅的不同');
        },
        afterCommit: (s) {
          expect(s.debugTipBlocks, greaterThanOrEqualTo(2));
        },
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('来回涂 1500 个点，L1：接着折好的部分画，每帧 ≡ 冷渲染的蒙版，晋升之后命中', () async {
      StrokeFold.debugCellEdge = 64;
      var kept = 0;
      await maskScenario(
        '蒙版来回涂 L1',
        withLocals('crop'),
        _scrub(34),
        1,
        checkEvery: 50,
        onFrame: (_, s) async => kept = math.max(kept, s.debugFoldImages),
      );
      expect(kept, greaterThan(1));
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('画笔组件带颜色门（自动蒙版）：笔尖周围备块、走出去再备，每帧 ≡ 冷渲染的蒙版，L1', () async {
      DocGraphBuilder.debugAutoMask = true;
      LiveSession.debugTipMargin = 8;
      await maskScenario(
        '带门的蒙版 L1',
        withAutoMask(withLocals('crop')),
        _walk(241, Vec2(cx - 70, cy - 10), points: 60, radius: 26, step: 7),
        1,
        dropCoverage: true,
        checkEvery: 4,
        afterCommit: (s) => expect(s.debugTipBlocks, greaterThanOrEqualTo(2)),
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('带相减的画笔和相交的明亮度范围（蒙版读调色之后的图），L1', () async {
      await maskScenario('明亮度范围的蒙版 L1', rich(), _walk(16, Vec2(cx - 30, cy - 30), radius: 18), 1);
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('带相减的画笔和相交的颜色范围（取的是画面正中的颜色），L1', () async {
      final plain = rich().copyWith(locals: const []);
      final bounds = DocRenderExecutor.outputLayer(plain, DocPurpose.viewport, 1).bounds;
      final px = (await cold(plain, 1, [bounds]))[bounds]!;
      final at = ((bounds.height ~/ 2) * bounds.width + bounds.width ~/ 2) * 4;
      final picked = [px[at] / 255, px[at + 1] / 255, px[at + 2] / 255];
      final d = rich(
        range: ColorRangeComponent(id: const NodeId('c_range'), op: MaskOp.intersect, samples: [picked]),
      );
      // 前提：只算颜色范围时，蒙版取得到 0、中间值、1
      final only = (await cold(
        d.updateLocal(
          _local,
          (l) => l.copyWith(
            components: [
              ColorRangeComponent(id: const NodeId('c_range'), op: MaskOp.add, samples: [picked]),
            ],
          ),
        ),
        1,
        [bounds],
        mask: _local,
      ))[bounds]!;
      var zero = 0, mid = 0, one = 0;
      for (var i = 0; i < only.length; i += 4) {
        only[i] == 0 ? zero++ : (only[i] == 255 ? one++ : mid++);
      }
      expect([zero, mid, one], everyElement(greaterThan(100)), reason: '蒙版里 0 / 中间值 / 1 的像素数');
      await maskScenario('颜色范围的蒙版 L1', d, _walk(16, Vec2(cx - 30, cy - 30), radius: 18), 1);
    }, timeout: const Timeout(Duration(minutes: 20)));
  });

  group('目标的各种情形', () {
    test('目标没有图、图是别的文档的：会话自己整块画出来，画面 ≡ 冷渲染', () async {
      final base = docs['locals']!;
      final other = base.copyWith(develop: base.develop.copyWith(exposure: -1));
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final ids = layer.tiles;
      final good = await tilesOf(ex, base, 1, ids);
      final stale = await tilesOf(ex, other, 1, ids);
      final screen = _Screen({});
      final targets = <LiveTarget>[];
      for (var i = 0; i < ids.length; i++) {
        final rect = layer.rectOf(ids[i]);
        switch (i % 3) {
          case 0:
            screen.targets[rect] = good[ids[i]]!.image.clone();
            targets.add(LiveTarget(rect, image: good[ids[i]]!.image, key: good[ids[i]]!.key));
          case 1:
            // 没有图
            screen.targets[rect] = null;
            targets.add(LiveTarget(rect));
          default:
            // 画面上是别的文档的 tile（键对不上）：不能当底
            screen.targets[rect] = stale[ids[i]]!.image.clone();
            targets.add(LiveTarget(rect, image: stale[ids[i]]!.image, key: stale[ids[i]]!.key));
        }
      }
      final session = await ex.beginLive(req(base, 1), apply: _into(), targets: targets);
      try {
        final stroke = _walk(17, Vec2(cx - 100, cy - 40), points: 50);
        screen.show(await session.update(_prefix(stroke, 3)));
        expect(session.debugFullTargets, 4, reason: '6 个目标里 4 个没有可用的底图');
        final rects = [for (final id in ids) layer.rectOf(id)];
        // 没有图的目标现在有了（会话画的）
        expect((await screen.pixels()).keys.toSet(), rects.toSet());
        expectSame(await screen.pixels(), await cold(_into()(base, _prefix(stroke, 3)), 1, rects), '第一帧');
        screen.show(await session.update(stroke));
        expectSame(await screen.pixels(), await cold(_into()(base, stroke), 1, rects), '最后一帧');
        final promo = await session.commit(_committed(stroke));
        await promo.coverageStored;
        // 原来没有可用的底图的目标都晋升（会话画出来的）；有底图、这一笔又没有碰到的不用
        final fresh = {
          for (var i = 0; i < ids.length; i++)
            if (i % 3 != 0) layer.rectOf(ids[i]),
        };
        expect(promo.finals.keys.toSet().containsAll(fresh), isTrue, reason: '原来没有图的目标也要晋升：${promo.finals.keys}');
        promo.dispose();
      } finally {
        session.cancel();
        screen.dispose();
        for (final t in [...good.values, ...stale.values]) {
          t.image.dispose();
        }
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('从实时会话放进缓存的图都另存过（独立的图，不带着绘制记录）', () async {
      // 只有 toImageSync 的路径上有这回事（Skia：主机、Windows）；Impeller 上图本来就是独立的
      if (ui.ImageFilter.isShaderFilterSupported) return;
      // 记下每个图句柄是在哪里建的：toImageSync 直接出来的图带着绘制记录（和它读过的那些图），另存过的（toImage）不带
      final created = <(ui.Image, String)>[];
      final prev = ui.Image.onCreate;
      ui.Image.onCreate = (img) {
        created.add((img, StackTrace.current.toString()));
        prev?.call(img);
      };
      addTearDown(() => ui.Image.onCreate = prev);
      bool raw(ui.Image img) => created.firstWhere((c) => img.isCloneOf(c.$1), orElse: () => (img, '')).$2.contains('toImageSync');
      final base = docs['locals']!;
      // 第三遍：整层的目标按格子定过（格子在松手时才拼成整张另存）
      for (final (whole, cells) in [(false, false), (true, false), (true, true)]) {
        LiveSession.debugSettleAfter = cells ? 1 : null;
        LiveSession.debugCellEdge = cells ? 96 : null;
        created.clear();
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
        // 目标都没有图：会话第一帧把它们整块画出来；这一笔只碰到一小块，别的目标到松手都没有再并过补丁
        final rects = whole ? [layer.bounds] : [for (final id in layer.tiles) layer.rectOf(id)];
        final session = await ex.beginLive(req(base, 1), apply: _into(), targets: [for (final r in rects) LiveTarget(r)]);
        final stroke = _walk(
          31,
          Vec2(cx - 100, cy - 40),
          points: 12,
          radius: 8,
          within: ui.Rect.fromLTWH(cx - 130, cy - 70, 60, 60),
        );
        (await session.update(_prefix(stroke, 2)))?.dispose();
        (await session.update(stroke))?.dispose();
        expect(session.debugFullTargets, rects.length);
        if (cells) expect(session.debugCellSettles, greaterThan(0));
        final promo = await session.commit(_committed(stroke));
        await promo.coverageStored;
        var checked = 0;
        for (final (kind, img) in cache.debugImages) {
          // 源图的层级不另存（整图缩小出来的层级：另存比重新缩小还贵，它的链只有源图和中间那几级）
          if (kind == CacheKind.sourceLevel) continue;
          expect(
            raw(img),
            isFalse,
            reason: '缓存里 ${kind.name} 的一张图（${img.width}×${img.height}，目标是${whole ? '整层' : ' tile'}）没有另存：'
                '它是 toImageSync 直接出来的',
          );
          checked++;
        }
        expect(checked, greaterThan(rects.length), reason: '目标的最终图、组件的覆盖率都应该在缓存里');
        for (final f in promo.finals.values) {
          expect(raw(f.image), isFalse, reason: '交给调用方的图没有另存');
        }
        promo.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('④ cancel：缓存里的条目数不变，没有活着的图句柄，落笔前的文档照常命中', () async {
      final base = withLocals('crop');
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = await tilesOf(ex, base, 1, layer.tiles);
      final stroke = _walk(18, Vec2(cx - 60, cy), points: 60);
      // 先开一次、放弃：进程里共用的东西（占位图……）不算泄漏
      final first = await ex.beginLive(req(base, 1), apply: _into(), targets: [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ]);
      first.cancel();
      final entries = cache.length, bytes = cache.bytes;
      final live = LiveImages();
      try {
        final session = await ex.beginLive(req(base, 1), apply: _into(), targets: [
          for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
        ]);
        expect(cache.length, entries, reason: '检查点都在缓存里：开会话不往里放东西');
        final overlays = <LiveOverlay>[];
        var have = 0;
        while (have < stroke.points.length) {
          have = math.min(stroke.points.length, have + 4);
          final o = await session.update(_prefix(stroke, have));
          if (o != null) overlays.add(o);
        }
        expect(overlays, isNotEmpty);
        session.cancel();
        expect(await session.update(stroke), isNull, reason: '放弃之后不再出东西');
        for (final o in overlays) {
          o.dispose();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
        expect(cache.length, entries, reason: '放弃之后缓存里的条目数与落笔前相同');
        expect(cache.bytes, bytes);
        await live.settle();
        expect(live.created, greaterThan(30));
        expect(live.count, 0, reason: '还有 ${live.count} 个图句柄没有释放\n${live.describe()}');
      } finally {
        live.stop();
      }
      // 落笔前的文档照常命中
      final before = Map.of(ex.debugNodeRuns);
      final again = await tilesOf(ex, base, 1, layer.tiles);
      expect(ex.debugNodeRuns, before);
      for (final id in layer.tiles) {
        expect(listEquals(await _pixels(again[id]!.image), await _pixels(tiles[id]!.image)), isTrue);
        again[id]!.image.dispose();
        tiles[id]!.image.dispose();
      }
      cache.clear();
    }, timeout: const Timeout(Duration(minutes: 20)));

    for (final (gated, note) in [(false, ''), (true, '（画笔组件带颜色门）')]) {
      test('⑥ 涂抹中视口变了：放弃原来的会话，按新的层和目标另开一个接着出，结果仍 ≡ 冷渲染$note', () async {
        DocGraphBuilder.debugAutoMask = gated;
        final base = gated ? withAutoMask(withLocals('crop')) : withLocals('crop');
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final stroke = _walk(19, Vec2(cx - 90, cy - 30), points: 100);

        Future<({LiveSession session, _Screen screen, List<TileRect> rects})> open(int lod, bool Function(TileId t) pick) async {
          final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
          final ids = [for (final t in layer.tiles) if (pick(t)) t];
          final tiles = await tilesOf(ex, base, lod, ids);
          final screen = _Screen({for (final id in ids) layer.rectOf(id): tiles[id]!.image});
          final session = await ex.beginLive(req(base, lod), apply: _into(), targets: [
            for (final id in ids) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
          ]);
          return (session: session, screen: screen, rects: [for (final id in ids) layer.rectOf(id)]);
        }

        // L0，左上的几个 tile
        var v = await open(0, (t) => t.ix <= 3 && t.iy <= 2);
        try {
          for (var have = 3; have <= 40; have += 3) {
            v.screen.show(await v.session.update(_prefix(stroke, have)));
          }
          expectSame(await v.screen.pixels(), await cold(_into()(base, _prefix(stroke, 39)), 0, v.rects), '换视口之前');
          // 缩小到 L1（另一层、另一批目标）：原来的会话放弃，新的会话第一帧就要把已经画的那一段都补上
          v.session.cancel();
          v.screen.dispose();
          v = await open(1, (_) => true);
          v.screen.show(await v.session.update(_prefix(stroke, 42)));
          expectSame(await v.screen.pixels(), await cold(_into()(base, _prefix(stroke, 42)), 1, v.rects), '换到 L1 的第一帧');
          for (var have = 45; have <= 70; have += 3) {
            v.screen.show(await v.session.update(_prefix(stroke, have)));
          }
          // 平移（同一层、另一批目标）
          v.session.cancel();
          v.screen.dispose();
          v = await open(1, (t) => t.ix >= 1);
          for (var have = 72; have <= 100; have += 4) {
            v.screen.show(await v.session.update(_prefix(stroke, have)));
          }
          final fin = _committed(stroke);
          expectSame(await v.screen.pixels(), await cold(_into()(base, fin), 1, v.rects), '最后一帧');
          final promo = await v.session.commit(fin);
          await promo.coverageStored;
          promo.dispose();
        } finally {
          v.session.cancel();
          v.screen.dispose();
          cache.clear();
        }
      }, timeout: const Timeout(Duration(minutes: 20)));
    }

    test('连着画第二笔：上一笔晋升之后，开下一个会话不用重新 warp、不用重画笔画', () async {
      final base = withLocals('crop');
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final ids = layer.tiles;
      var doc = base;
      var tiles = await tilesOf(ex, doc, 0, ids);
      try {
        for (final (k, from) in [(1, Vec2(cx - 100, cy - 40)), (2, Vec2(cx + 10, cy + 20))]) {
          final runs = Map.of(ex.debugNodeRuns);
          final drawn = ex.debugStrokesDrawn;
          final session = await ex.beginLive(req(doc, 0), apply: _into(), targets: [
            for (final id in ids) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
          ]);
          if (k == 2) {
            expect(ex.debugNodeRuns, runs, reason: '第二笔：检查点都在缓存里');
            expect(ex.debugStrokesDrawn, drawn, reason: '第二笔：这个组件的覆盖率上一笔已经晋升');
          }
          final stroke = _walk(20 + k, from, points: 40).copyWith(id: NodeId('s_live$k'));
          for (var have = 4; have <= 40; have += 4) {
            (await session.update(_prefix(stroke, have)))?.dispose();
          }
          final fin = _committed(stroke);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          promo.dispose();
          doc = _into()(doc, fin);
          for (final t in tiles.values) {
            t.image.dispose();
          }
          final before = Map.of(ex.debugNodeRuns);
          tiles = await tilesOf(ex, doc, 0, ids);
          expect(ex.debugNodeRuns, before, reason: '第 $k 笔晋升之后全部命中');
        }
        final got = {for (final id in ids) layer.rectOf(id): await _pixels(tiles[id]!.image)};
        expectSame(got, await cold(doc, 0, got.keys), '两笔之后');
      } finally {
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('没有缓存的执行器也能开会话（检查点现算、自己留着）', () async {
      final base = docs['locals']!;
      final ex = DocRenderExecutor(shaders);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 2);
      final first = await ex.render(req(base, 2));
      final screen = _Screen({layer.bounds: first.image});
      final session = await ex.beginLive(req(base, 2), apply: _into(), targets: [LiveTarget(layer.bounds, image: first.image)]);
      try {
        final stroke = _walk(23, Vec2(cx - 50, cy - 20), points: 30, radius: 24);
        for (var have = 5; have <= 30; have += 5) {
          screen.show(await session.update(_prefix(stroke, have)));
        }
        expectSame(await screen.pixels(), await cold(_into()(base, stroke), 2, [layer.bounds]), '没有缓存');
        final promo = await session.commit(_committed(stroke));
        await promo.coverageStored;
        expect(promo.finals.keys, [layer.bounds]);
        promo.dispose();
      } finally {
        session.cancel();
        screen.dispose();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));
  });

  // ── 修饰笔画（阶段 7c）：仿制、历史画笔与局部画笔走同一个会话 ──
  //
  // 判据同上（①②③⑤）：途中每一帧 ≡「文档 + 这一笔的前缀」的冷渲染，最后一帧 ≡ 提交后，晋升之后渲染提交后的文档
  // 一个节点都不执行。另外：规范空间那一侧也存回去了（下一笔开会话时检查点直接在缓存里；只有基层时整层的修饰结果
  // 也晋升了：之后改调色，修饰段一个都不执行）
  group('修饰笔画：途中 ≡ 前缀的冷渲染，最后一帧 ≡ 提交后，晋升之后全部命中', () {
    EditDocument sharpened(EditDocument d) =>
        d.copyWith(develop: d.develop.copyWith(sharpenAmount: 60, sharpenRadius: 1.2));

    test('仿制，没有别的修饰（新建一层），没有几何，L0，tile', () async {
      final r = await scenario(
        '仿制 L0',
        base: docs['develop']!,
        stroke: _walk(41, Vec2(cx - 120, cy - 30), radius: 14),
        apply: _clone(const Vec2(90, -50)),
        lod: 0,
        retouch: true,
        afterFrames: (s) async {
          expect(s.debugFullTargets, 0);
          expect(s.debugFallbacks, 0);
          expect(s.debugPatchPixels / s.debugFrames, lessThan(kW * kH / 20));
        },
      );
      expect(r.frames, greaterThan(20));
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('仿制，画在已有的修饰笔画上面、源也落在它们上面，L0，tile', () async {
      await scenario(
        '仿制，已有修饰 L0',
        base: docs['retouch']!,
        // 已有的仿制在 (cx − 120, cy + 10)–(cx − 60, cy + 30)，历史画笔在 (cx ± 30, cy − 120)
        stroke: _walk(42, Vec2(cx - 140, cy + 20), radius: 16, step: 6),
        apply: _clone(const Vec2(70, -110)),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('仿制，边缘感知关着（产品的默认）：文档里有带 refine 的组件照常开会话，L0 / L1，tile', () async {
      for (final lod in [0, 1]) {
        await scenario(
          '仿制，有带 refine 的组件 L$lod',
          base: docs['refine']!,
          // 留在裁剪框的原像里面：伸出备好的区域的单元松手时不另存补丁
          stroke: _walk(133 + lod, Vec2(cx - 20, cy - 50), radius: 14, within: const ui.Rect.fromLTWH(220, 130, 300, 200)),
          apply: _clone(const Vec2(-110, 70)),
          lod: lod,
          retouch: true,
        );
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('仿制，源很远（另备一块），L1，tile', () async {
      await scenario(
        '仿制，源很远 L1',
        base: docs['retouch']!,
        stroke: _walk(43, const Vec2(100, 100), radius: 12, within: const ui.Rect.fromLTWH(40, 40, 160, 160)),
        apply: _clone(const Vec2(500, 300)),
        lod: 1,
        ids: (layer) => [layer.tiles.first],
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('仿制，L2，只有基层（整层一张）：整层的修饰结果也晋升', () async {
      await scenario(
        '仿制 L2 基层',
        base: docs['retouch']!,
        stroke: _walk(44, Vec2(cx - 100, cy + 40), radius: 18),
        apply: _clone(const Vec2(-120, -80)),
        lod: 2,
        whole: true,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('仿制，全都有（镜头 + 色差 + 透视 + 旋转 + 裁剪、局部调整、锐化），L0，tile', () async {
      await scenario(
        '仿制，全都有 L0',
        base: sharpened(docs['everything']!),
        stroke: _walk(45, Vec2(cx - 60, cy - 20), radius: 14),
        apply: _clone(const Vec2(80, 60)),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('仿制，全都有，L1，只有基层', () async {
      await scenario(
        '仿制，全都有 L1 基层',
        base: sharpened(docs['everything']!),
        stroke: _walk(46, Vec2(cx + 40, cy + 30), radius: 20),
        apply: _clone(const Vec2(-90, 40)),
        lod: 1,
        whole: true,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('仿制，画到图的边上（取样位置钳边、旋转之后画面里有源图之外的地方），L0，tile', () async {
      final d = docs['develop']!.copyWith(
        geometry: const DocumentGeometry(orient: OrientGeometry(straighten: 8)),
      );
      await scenario(
        '仿制，图的边上',
        base: d,
        stroke: _walk(47, Vec2(20, cy), radius: 16, within: const ui.Rect.fromLTWH(0, 40, 80, kH - 80.0)),
        apply: _clone(const Vec2(200, 10)),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('仿制，带降噪，L1，tile', () async {
      await scenario(
        '仿制，降噪 L1',
        base: docs['denoise']!,
        stroke: _walk(48, Vec2(cx - 80, cy), radius: 14),
        apply: _clone(const Vec2(100, 30)),
        lod: 1,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('历史画笔，快照已经在文档里，画在已有的仿制上面，L0，tile', () async {
      await scenario(
        '历史画笔 L0',
        base: docs['retouch']!.copyWith(develop: docs['develop']!.develop),
        stroke: _walk(51, Vec2(cx - 130, cy + 15), radius: 16, hardness: 0.6),
        apply: _history(const NodeId('h_before'), null),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('历史画笔，第一次用这个快照（这一笔把它写进文档），快照里有修饰笔画，L1，只有基层', () async {
      final base = docs['retouch']!;
      final snap = HistorySnapshot(
        label: '早先',
        at: DateTime.utc(2026, 12, 1),
        fromRevision: 2,
        // 快照里只有那一笔仿制；现在的文档比它多了三笔
        retouch: RetouchStack(
          layers: [base.retouch.layers.first.copyWith(strokes: [base.retouch.layers.first.strokes.first])],
        ),
      );
      await scenario(
        '历史画笔，新快照 L1 基层',
        base: base,
        stroke: _walk(52, Vec2(cx + 60, cy - 60), radius: 22, hardness: 0.6),
        apply: _history(const NodeId('h_new'), snap),
        lod: 1,
        whole: true,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('修饰笔画：层、段、松手那一刻的几种情形', () {
    EditDocument layerOpacity(EditDocument d, double opacity) => d.copyWith(
      retouch: RetouchStack(layers: [for (final l in d.retouch.layers) l.copyWith(opacity: opacity)]),
    );

    test('层不透明度 0.6、这一层已有笔画（每帧多一个混合的 pass，层输入现拼），L0，tile', () async {
      await scenario(
        '仿制，层不透明度 0.6 L0',
        base: layerOpacity(docs['retouch']!, 0.6),
        stroke: _walk(81, Vec2(cx - 140, cy + 20), radius: 16, step: 6, points: 60),
        apply: _clone(const Vec2(70, -110)),
        lod: 0,
        retouch: true,
        canonPromoted: false,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('层不透明度 0.6、历史画笔，L1，只有基层', () async {
      await scenario(
        '历史画笔，层不透明度 0.6 L1 基层',
        base: layerOpacity(docs['retouch']!, 0.6),
        stroke: _walk(82, Vec2(cx - 130, cy + 15), radius: 18, hardness: 0.6, points: 60),
        apply: _history(const NodeId('h_before'), null),
        lod: 1,
        whole: true,
        retouch: true,
        canonPromoted: false,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('层不透明度 0.5、这一层还没有笔画（前面另有一层），L0，tile', () async {
      final d = docs['retouch']!;
      final base = d.copyWith(
        retouch: RetouchStack(layers: [...d.retouch.layers, const RetouchLayer(id: NodeId('r_top'), opacity: 0.5)]),
      );
      await scenario(
        '仿制，空的半透明层 L0',
        base: base,
        stroke: _walk(83, Vec2(cx - 140, cy + 20), radius: 16, step: 6, points: 60),
        apply: _clone(const Vec2(60, -100)),
        lod: 0,
        retouch: true,
        canonPromoted: false,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('两层：画在后一层上（前一层的笔画在它下面、源也读到它们），L1，tile', () async {
      final d = docs['retouch']!;
      final base = d.copyWith(
        retouch: RetouchStack(
          layers: [
            ...d.retouch.layers,
            RetouchLayer(
              id: const NodeId('r_top'),
              strokes: [
                RetouchStroke(
                  stroke: strokeOf('s_top', [Vec2(cx - 20, cy + 60), Vec2(cx + 70, cy + 40)], radius: 16, hardness: 0.8),
                  toolId: 'clone',
                  toolVersion: 1,
                  data: const OffsetToolData(Vec2(-150, -40)),
                ),
              ],
            ),
          ],
        ),
      );
      await scenario(
        '仿制，两层 L1',
        base: base,
        stroke: _walk(84, Vec2(cx - 60, cy + 30), radius: 14),
        apply: _clone(const Vec2(-80, -30)),
        lod: 1,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('与上一段同段、像素矩形却碰到上一段的笔画（粗的层上）：段输入现拼，每帧 ≡ 冷渲染', () async {
      // 已有的一笔仿制 A 的外包右边是 x = cx − 38（半径 22）。新的一笔读的区域离它 14 个 C 像素：依赖分段在 C 里
      // 判断（各留 4 + 2 个像素）不相交，同段；L2 上它读的像素矩形与 A 的单元的像素矩形（各外扩两三个像素 = 十来个
      // C 像素）相交
      final base = docs['retouch']!.copyWith(
        retouch: RetouchStack(layers: [docs['retouch']!.retouch.layers.first.copyWith(strokes: [docs['retouch']!.retouch.layers.first.strokes.first])]),
      );
      final a = (base.retouch.layers.first.strokes.first as RetouchStroke).stroke.bounds!;
      // 这一笔：竖着的一条线，半径 10，在 A 右边很远处；偏移让它读的区域的左边落在 A 的右边 + 20
      final x = cx + 150.0;
      final offset = Vec2(a.right + 20 + 10 - x, 0);
      final stroke = Stroke(
        id: const NodeId('s_live'),
        radius: 10,
        hardness: 0.8,
        points: StrokePoints.fromVecs([for (var i = 0; i < 24; i++) Vec2(x, a.top - 10 + i * 3.0)]),
      );
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 2);
      final res = await ex.render(req(base, 2));
      final screen = _Screen({layer.bounds: res.image});
      final put = _clone(offset);
      final session = await ex.beginLive(req(base, 2), apply: put, targets: [LiveTarget(layer.bounds, image: res.image)]);
      try {
        final composes = ex.debugLiveComposes;
        for (final have in const [1, 4, 9, 16, 24]) {
          screen.show(await session.update(_prefix(stroke, have)));
          expectSame(await screen.pixels(), await cold(put(base, _prefix(stroke, have)), 2, [layer.bounds]), '同段、像素相交，前 $have 个点');
        }
        expect(ex.debugLiveComposes, greaterThan(composes), reason: '这个用例要走到「段输入现拼」的那条路');
        final fin = _committed(stroke);
        final promo = await session.commit(fin);
        await promo.coverageStored;
        expect(listEquals(await _pixels(promo.finals[layer.bounds]!.image), (await cold(put(base, fin), 2, [layer.bounds]))[layer.bounds]), isTrue);
        promo.dispose();
      } finally {
        session.cancel();
        screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('最后一个修饰层关着：这一笔不影响画面，会话什么都不出，提交后的键不变', () async {
      final d = docs['retouch']!;
      final base = d.copyWith(
        retouch: RetouchStack(layers: [...d.retouch.layers, const RetouchLayer(id: NodeId('r_off'), enabled: false)]),
      );
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = await tilesOf(ex, base, 1, layer.tiles);
      final put = _clone(const Vec2(60, 40));
      final stroke = _walk(85, Vec2(cx, cy), points: 30);
      final session = await ex.beginLive(req(base, 1), apply: put, targets: [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ]);
      expect(session.affects, isFalse);
      expect(session.readyToStart, isTrue, reason: '没有要等的东西');
      expect(await session.update(_prefix(stroke, 12)), isNull);
      final fin = _committed(stroke);
      final promo = await session.commit(fin);
      expect(promo.finals, isEmpty);
      expect(promo.promoted, isTrue);
      final committed = put(base, fin);
      expect((committed.retouch.layers.last.strokes.single as RetouchStroke).id, stroke.id, reason: '这一笔照常进了那一层');
      final again = await tilesOf(ex, committed, 1, layer.tiles);
      for (final id in layer.tiles) {
        expect(again[id]!.key, tiles[id]!.key, reason: '关着的层里加一笔，键不变');
        again[id]!.image.dispose();
        tiles[id]!.image.dispose();
      }
      cache.clear();
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('cancel：缓存里的条目数不变，没有活着的图句柄；修复类的工具不开这种会话', () async {
      final base = docs['retouch']!.copyWith(develop: docs['develop']!.develop);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = await tilesOf(ex, base, 1, layer.tiles);
      List<LiveTarget> targets() => [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ];
      final put = _clone(const Vec2(-70, 50));
      final stroke = _walk(86, Vec2(cx - 60, cy), points: 60);
      // 先开一次、备好、放弃：规范空间的检查点进了缓存，进程里共用的东西也都在了
      final first = await ex.beginLive(req(base, 1), apply: put, targets: targets());
      await first.prepareAhead();
      expect(first.readyToStart, isTrue);
      first.cancel();
      final entries = cache.length, bytes = cache.bytes;
      final live = LiveImages();
      try {
        final session = await ex.beginLive(req(base, 1), apply: put, targets: targets());
        expect(session.readyToStart, isTrue, reason: '检查点都在缓存里');
        expect(cache.length, entries, reason: '开会话不往缓存里放东西');
        final overlays = <LiveOverlay>[];
        var have = 0;
        while (have < stroke.points.length) {
          have = math.min(stroke.points.length, have + 4);
          final o = await session.update(_prefix(stroke, have));
          if (o != null) overlays.add(o);
        }
        expect(overlays, isNotEmpty);
        session.cancel();
        expect(await session.update(stroke), isNull, reason: '放弃之后不再出东西');
        for (final o in overlays) {
          o.dispose();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
        expect(cache.length, entries, reason: '放弃之后缓存里的条目数与落笔前相同');
        expect(cache.bytes, bytes);
        await live.settle();
        expect(live.count, 0, reason: '还有 ${live.count} 个图句柄没有释放\n${live.describe()}');
      } finally {
        live.stop();
      }
      // 污点修复的源点松手之后才搜：涂抹中没有结果可出，不开会话（修复开：见「修复」那一组）
      EditDocument spot(EditDocument d, Stroke s) => d.appendRetouchStroke(
        RetouchStroke(stroke: s, toolId: 'spotHeal', toolVersion: 1, data: SpotHealData.pending),
      );
      await expectLater(ex.beginLive(req(base, 1), apply: spot, targets: targets()), throwsUnsupportedError);
      expect(DocRenderExecutor.debugLiveSessions, 0);
      for (final t in tiles.values) {
        t.image.dispose();
      }
      cache.clear();
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('点一下就松手（没有 update 过）、会话还没有备好时松手：commit 里补一帧，晋升的 ≡ 提交后的冷渲染', () async {
      final base = docs['retouch']!.copyWith(develop: docs['develop']!.develop);
      for (final whole in [false, true]) {
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final lod = whole ? 2 : 0;
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
        final rects = whole ? [layer.bounds] : [for (final id in layer.tiles) layer.rectOf(id)];
        final wholeRes = whole ? await ex.render(req(base, lod)) : null;
        final tiles = whole ? const <TileId, ({ui.Image image, int key})>{} : await tilesOf(ex, base, lod, layer.tiles);
        // 缓存清掉：检查点都不在（会话没备好）
        cache.clear();
        final put = _clone(const Vec2(55, -35));
        final session = await ex.beginLive(req(base, lod), apply: put, targets: [
          if (whole)
            LiveTarget(layer.bounds, image: wholeRes!.image)
          else
            for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
        ]);
        expect(session.readyToStart, isFalse, reason: '规范空间的检查点不在缓存里');
        final tap = Stroke(id: const NodeId('s_tap'), radius: 14, hardness: 0.8, points: StrokePoints.fromVecs([Vec2(cx - 20, cy + 10)]));
        final promo = await session.commit(tap);
        await promo.coverageStored;
        expect(promo.promoted, isTrue);
        expect(promo.finals, isNotEmpty);
        final want = await cold(put(base, tap), lod, rects);
        for (final e in promo.finals.entries) {
          expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '点一下（whole=$whole）：晋升的 ${e.key} ≠ 冷渲染');
        }
        promo.dispose();
        wholeRes?.dispose();
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('涂抹中视口变了：放弃原来的会话，按新的层和目标另开一个接着出，结果仍 ≡ 冷渲染', () async {
      final base = docs['retouch']!.copyWith(geometry: docs['crop']!.geometry, develop: docs['develop']!.develop);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final put = _clone(const Vec2(45, 60));
      final stroke = _walk(87, Vec2(cx - 90, cy - 30), points: 100);
      Future<({LiveSession session, _Screen screen, List<TileRect> rects})> open(int lod, bool Function(TileId t) pick) async {
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
        final ids = [for (final t in layer.tiles) if (pick(t)) t];
        final tiles = await tilesOf(ex, base, lod, ids);
        final screen = _Screen({for (final id in ids) layer.rectOf(id): tiles[id]!.image});
        final session = await ex.beginLive(req(base, lod), apply: put, targets: [
          for (final id in ids) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
        ]);
        return (session: session, screen: screen, rects: [for (final id in ids) layer.rectOf(id)]);
      }

      var v = await open(0, (t) => t.ix <= 3 && t.iy <= 2);
      try {
        for (var have = 3; have <= 40; have += 3) {
          v.screen.show(await v.session.update(_prefix(stroke, have)));
        }
        expectSame(await v.screen.pixels(), await cold(put(base, _prefix(stroke, 39)), 0, v.rects), '换视口之前');
        v.session.cancel();
        v.screen.dispose();
        v = await open(1, (_) => true);
        v.screen.show(await v.session.update(_prefix(stroke, 42)));
        expectSame(await v.screen.pixels(), await cold(put(base, _prefix(stroke, 42)), 1, v.rects), '换到 L1 的第一帧');
        for (var have = 45; have <= 70; have += 3) {
          v.screen.show(await v.session.update(_prefix(stroke, have)));
        }
        v.session.cancel();
        v.screen.dispose();
        v = await open(1, (t) => t.ix >= 1);
        for (var have = 72; have <= 100; have += 4) {
          v.screen.show(await v.session.update(_prefix(stroke, have)));
        }
        final fin = _committed(stroke);
        expectSame(await v.screen.pixels(), await cold(put(base, fin), 1, v.rects), '最后一帧');
        final promo = await v.session.commit(fin);
        await promo.coverageStored;
        promo.dispose();
      } finally {
        v.session.cancel();
        v.screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('松手时请求的属性与开会话时对不上：不晋升，规范空间那一侧也不存，缓存里什么都没有多', () async {
      addTearDown(() => debugDisableDither = false);
      final base = docs['retouch']!.copyWith(develop: docs['develop']!.develop, locals: docs['locals']!.locals);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = await tilesOf(ex, base, 1, layer.tiles);
      final put = _clone(const Vec2(60, -40));
      final stroke = _walk(88, Vec2(cx - 40, cy), points: 40);
      final session = await ex.beginLive(req(base, 1), apply: put, targets: [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ]);
      (await session.update(_prefix(stroke, 20)))?.dispose();
      (await session.update(stroke))?.dispose();
      final entries = cache.length, stored = LiveSession.debugCanonStored, unpromoted = LiveSession.debugUnpromoted;
      // 影响像素的调试开关在会话开着的时候变了（与「全尺寸的像素挂上了」同一类）
      debugDisableDither = true;
      final promo = await session.commit(_committed(stroke));
      await promo.coverageStored;
      expect(promo.promoted, isFalse);
      expect(promo.finals, isEmpty);
      expect(LiveSession.debugUnpromoted, unpromoted + 1);
      expect(LiveSession.debugCanonStored, stored);
      expect(cache.length, entries);
      debugDisableDither = false;
      for (final t in tiles.values) {
        t.image.dispose();
      }
      cache.clear();
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  // 修复（阶段 7c 第二个会话）：结果依赖整笔的边界（膜），会话每次更新把到目前为止的整笔重算一遍——每一次交出来的
  // ≡「文档 + 那个前缀」的冷渲染，追上最后一个点的那一次 ≡ 提交后的文档；晋升之后渲染提交后的文档一个节点都不
  // 执行，补丁和两张膜按提交后的键在缓存里（之后改调色不重算）
  group('修复：每次更新 ≡ 前缀的冷渲染，追上之后 ≡ 提交后，晋升之后全部命中', () {
    EditDocument sharpened(EditDocument d) =>
        d.copyWith(develop: d.develop.copyWith(sharpenAmount: 60, sharpenRadius: 1.2));

    test('修复，没有别的修饰（新建一层），没有几何，L0，tile', () async {
      final r = await scenario(
        '修复 L0',
        base: docs['develop']!,
        stroke: _walk(61, Vec2(cx - 120, cy - 30), radius: 14, points: 60),
        apply: _heal(const Vec2(90, -50)),
        lod: 0,
        retouch: true,
        afterFrames: (s) async {
          expect(s.lags, isTrue);
          expect(s.debugFullTargets, 0);
          expect(s.debugFallbacks, 0);
          expect(s.debugHealUpdates, s.debugFrames, reason: '一次更新把整笔重算一次');
        },
      );
      expect(r.frames, greaterThan(12));
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('修复，画在已有的修饰笔画上面、源也落在它们上面（源在更早的仿制 / 修复的补丁下面），L0，tile', () async {
      await scenario(
        '修复，已有修饰 L0',
        base: docs['retouch']!,
        stroke: _walk(62, Vec2(cx - 140, cy + 20), radius: 16, step: 6, points: 50),
        apply: _heal(const Vec2(70, -110)),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('修复，源很远（另备一块），L1，tile', () async {
      await scenario(
        '修复，源很远 L1',
        base: docs['retouch']!,
        stroke: _walk(63, const Vec2(100, 100), radius: 12, points: 50, within: const ui.Rect.fromLTWH(40, 40, 160, 160)),
        apply: _heal(const Vec2(500, 300)),
        lod: 1,
        ids: (layer) => [layer.tiles.first],
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('修复，L2，只有基层（整层一张）：整层的修饰结果也晋升', () async {
      await scenario(
        '修复 L2 基层',
        base: docs['retouch']!,
        stroke: _walk(64, Vec2(cx - 100, cy + 40), radius: 18, points: 50),
        apply: _heal(const Vec2(-120, -80)),
        lod: 2,
        whole: true,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('修复，全都有（镜头 + 色差 + 透视 + 旋转 + 裁剪、局部调整、锐化），L0，tile', () async {
      await scenario(
        '修复，全都有 L0',
        base: sharpened(docs['everything']!),
        stroke: _walk(65, Vec2(cx - 60, cy - 20), radius: 14, points: 45),
        apply: _heal(const Vec2(80, 60)),
        lod: 0,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('修复，全都有，L1，只有基层', () async {
      await scenario(
        '修复，全都有 L1 基层',
        base: sharpened(docs['everything']!),
        stroke: _walk(66, Vec2(cx + 40, cy + 30), radius: 20, points: 45),
        apply: _heal(const Vec2(-90, 40)),
        lod: 1,
        whole: true,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('修复，沿对角线的长笔（覆盖率矩形每次更新都长大：新圈进来、覆盖率为 0 的像素也在重画的范围里），L0，tile', () async {
      final pts = [for (var i = 0; i < 48; i++) Vec2(60 + i * 12.0, 50 + i * 8.0)];
      final stroke = Stroke(id: const NodeId('s_live'), radius: 10, hardness: 0.8, points: StrokePoints.fromVecs(pts));
      await scenario(
        '修复，对角线 L0',
        base: docs['retouch']!.copyWith(develop: docs['develop']!.develop),
        stroke: stroke,
        apply: _heal(const Vec2(40, -70)),
        lod: 0,
        retouch: true,
        checkEvery: 5,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('修复，画到图的边上、带降噪，L1，tile', () async {
      final d = docs['denoise']!.copyWith(geometry: const DocumentGeometry(orient: OrientGeometry(straighten: 8)));
      await scenario(
        '修复，图的边上 + 降噪',
        base: d,
        stroke: _walk(67, Vec2(20, cy), radius: 16, points: 40, within: const ui.Rect.fromLTWH(0, 40, 80, kH - 80.0)),
        apply: _heal(const Vec2(200, 10)),
        lod: 1,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('修复：层、段、松手那一刻的几种情形', () {
    EditDocument layerOpacity(EditDocument d, double opacity) => d.copyWith(
      retouch: RetouchStack(layers: [for (final l in d.retouch.layers) l.copyWith(opacity: opacity)]),
    );

    test('层不透明度 0.6、这一层已有笔画（补丁是混合之后的内容：不按单元的键存），L0，tile', () async {
      await scenario(
        '修复，层不透明度 0.6 L0',
        base: layerOpacity(docs['retouch']!, 0.6),
        stroke: _walk(91, Vec2(cx - 140, cy + 20), radius: 16, step: 6, points: 40),
        apply: _heal(const Vec2(70, -110)),
        lod: 0,
        retouch: true,
        canonPromoted: false,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('层不透明度 0.5、这一层还没有笔画（前面另有一层），L1，只有基层', () async {
      final d = docs['retouch']!;
      final base = d.copyWith(
        retouch: RetouchStack(layers: [...d.retouch.layers, const RetouchLayer(id: NodeId('r_top'), opacity: 0.5)]),
      );
      await scenario(
        '修复，空的半透明层 L1 基层',
        base: base,
        stroke: _walk(92, Vec2(cx - 140, cy + 20), radius: 16, step: 6, points: 40),
        apply: _heal(const Vec2(60, -100)),
        lod: 1,
        whole: true,
        retouch: true,
        canonPromoted: false,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('两层：画在后一层上（前一层的笔画在它下面、源也读到它们），L1，tile', () async {
      final d = docs['retouch']!;
      final base = d.copyWith(
        retouch: RetouchStack(
          layers: [
            ...d.retouch.layers,
            RetouchLayer(
              id: const NodeId('r_top'),
              strokes: [
                RetouchStroke(
                  stroke: strokeOf('s_top', [Vec2(cx - 20, cy + 60), Vec2(cx + 70, cy + 40)], radius: 16, hardness: 0.8),
                  toolId: 'heal',
                  toolVersion: 1,
                  data: const OffsetToolData(Vec2(-150, -40)),
                ),
              ],
            ),
          ],
        ),
      );
      await scenario(
        '修复，两层 L1',
        base: base,
        stroke: _walk(93, Vec2(cx - 60, cy + 30), radius: 14, points: 45),
        apply: _heal(const Vec2(-80, -30)),
        lod: 1,
        retouch: true,
      );
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('与上一段同段、像素矩形却碰到上一段的笔画（粗的层上）：段输入现拼，每次更新 ≡ 冷渲染，补丁和膜不按单元的键存', () async {
      // 与仿制的那一条同一个摆法：已有的一笔 A；新的一笔在右边很远处，取样偏移让它读的区域离 A 的外包 20 个 C 像素
      // （依赖分段在 C 里判断不相交，同段），L2 上它读的像素矩形与 A 的单元的像素矩形相交。修复读的是「目标和源」
      // 的外包，膜的外圈再宽出一圈：间隔留得比仿制大
      final base = docs['retouch']!.copyWith(
        retouch: RetouchStack(layers: [docs['retouch']!.retouch.layers.first.copyWith(strokes: [docs['retouch']!.retouch.layers.first.strokes.first])]),
      );
      final a = (base.retouch.layers.first.strokes.first as RetouchStroke).stroke.bounds!;
      final x = cx + 150.0;
      const r = 10.0;
      final halo = healHaloForRadius(r);
      final stroke = Stroke(
        id: const NodeId('s_live'),
        radius: r,
        hardness: 0.8,
        points: StrokePoints.fromVecs([for (var i = 0; i < 16; i++) Vec2(x, a.bottom + 40 + i * 3.0)]),
      );
      // 这一笔在 A 的下方偏右；源在它的正上方，读的外包的上边离 A 的下边 9 个 C 像素（> 分段留的 4 + 2 + 2）
      final offset = Vec2(0, -(40 - r - halo - 4 - 9));
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 2);
      final res = await ex.render(req(base, 2));
      final screen = _Screen({layer.bounds: res.image});
      final put = _heal(offset);
      // 摆得对不对：放进去之后与 A 同段（一个修饰段）
      final graph = DocGraphBuilder.build(put(base, stroke)).nodesFor(DocTap.retouched);
      final sameSegment = graph.whereType<RetouchSegmentNode>().length == 1;
      final session = await ex.beginLive(req(base, 2), apply: put, targets: [LiveTarget(layer.bounds, image: res.image)]);
      try {
        final composes = ex.debugLiveComposes;
        for (final have in const [1, 4, 9, 16]) {
          screen.show(await session.update(_prefix(stroke, have)));
          expectSame(await screen.pixels(), await cold(put(base, _prefix(stroke, have)), 2, [layer.bounds]), '修复，同段，前 $have 个点');
        }
        final stored = LiveSession.debugCanonStored;
        final fin = _committed(stroke);
        final promo = await session.commit(fin);
        await promo.coverageStored;
        expect(listEquals(await _pixels(promo.finals[layer.bounds]!.image), (await cold(put(base, fin), 2, [layer.bounds]))[layer.bounds]), isTrue);
        promo.dispose();
        if (sameSegment && ex.debugLiveComposes > composes) {
          expect(LiveSession.debugCanonStored, stored, reason: '现拼过段输入的那一次：补丁和膜不按单元的键存');
        }
        // 之后改调色（规范空间那一侧照常现算或者命中）：≡ 冷渲染
        final tweaked = put(base, fin).copyWith(develop: docs['develop']!.develop);
        final after = await ex.render(req(tweaked, 2));
        expect(listEquals(await _pixels(after.image), (await cold(tweaked, 2, [layer.bounds]))[layer.bounds]), isTrue);
        after.dispose();
      } finally {
        session.cancel();
        screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('最后一个修饰层关着：这一笔不影响画面，会话什么都不出，提交后的键不变', () async {
      final d = docs['retouch']!;
      final base = d.copyWith(
        retouch: RetouchStack(layers: [...d.retouch.layers, const RetouchLayer(id: NodeId('r_off'), enabled: false)]),
      );
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = await tilesOf(ex, base, 1, layer.tiles);
      final put = _heal(const Vec2(60, 40));
      final stroke = _walk(94, Vec2(cx, cy), points: 30);
      final session = await ex.beginLive(req(base, 1), apply: put, targets: [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ]);
      expect(session.affects, isFalse);
      expect(session.lags, isFalse, reason: '不影响画面的会话没有要算的东西');
      expect(await session.update(_prefix(stroke, 12)), isNull);
      final promo = await session.commit(_committed(stroke));
      expect(promo.finals, isEmpty);
      expect(promo.promoted, isTrue);
      for (final t in tiles.values) {
        t.image.dispose();
      }
      cache.clear();
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('cancel（一次更新还在途中也可以）：这一次交出 null，缓存里的条目数不变，没有活着的图句柄', () async {
      final base = docs['retouch']!.copyWith(develop: docs['develop']!.develop);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = await tilesOf(ex, base, 1, layer.tiles);
      List<LiveTarget> targets() => [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ];
      final put = _heal(const Vec2(-70, 50));
      final stroke = _walk(95, Vec2(cx - 60, cy), points: 40);
      // 先开一次、备好、画几次、放弃：规范空间的检查点进了缓存，进程里共用的东西也都在了
      final first = await ex.beginLive(req(base, 1), apply: put, targets: targets(), retouchReach: 30);
      await first.prepareAhead();
      expect(first.readyToStart, isTrue);
      (await first.update(_prefix(stroke, 5)))?.dispose();
      first.cancel();
      final entries = cache.length, bytes = cache.bytes;
      final live = LiveImages();
      try {
        final session = await ex.beginLive(req(base, 1), apply: put, targets: targets(), retouchReach: 30);
        expect(session.readyToStart, isTrue, reason: '检查点都在缓存里');
        expect(cache.length, entries, reason: '开会话不往缓存里放东西');
        final overlays = <LiveOverlay>[];
        for (final have in const [4, 12, 24]) {
          final o = await session.update(_prefix(stroke, have));
          if (o != null) overlays.add(o);
        }
        expect(overlays, hasLength(3));
        // 下一次更新途中放弃：整笔的膜和补丁已经算完、正要出图（停在 debugBeforeRender 上）
        final reached = Completer<void>(), gate = Completer<void>();
        LiveSession.debugBeforeRender = () {
          if (!reached.isCompleted) reached.complete();
          return gate.future;
        };
        addTearDown(() => LiveSession.debugBeforeRender = null);
        final pending = session.update(_prefix(stroke, 40));
        await reached.future;
        session.cancel();
        gate.complete();
        LiveSession.debugBeforeRender = null;
        expect(await pending, isNull, reason: '途中被放弃的那一次不出东西，也不抛');
        expect(await session.update(stroke), isNull, reason: '放弃之后不再出东西');
        expect((await session.commit(_committed(stroke))).finals, isEmpty, reason: '放弃之后的 commit 没有可晋升的');
        for (final o in overlays) {
          o.dispose();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
        expect(cache.length, entries, reason: '放弃之后缓存里的条目数与落笔前相同');
        expect(cache.bytes, bytes);
        await live.settle();
        expect(live.count, 0, reason: '还有 ${live.count} 个图句柄没有释放\n${live.describe()}');
      } finally {
        live.stop();
      }
      for (final t in tiles.values) {
        t.image.dispose();
      }
      cache.clear();
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('点一下就松手（没有 update 过）、会话还没有备好时松手、一次更新还在途中时松手：commit 里算最后一次，晋升的 ≡ 提交后的冷渲染', () async {
      final base = docs['retouch']!.copyWith(develop: docs['develop']!.develop);
      for (final whole in [false, true]) {
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final lod = whole ? 2 : 0;
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
        final rects = whole ? [layer.bounds] : [for (final id in layer.tiles) layer.rectOf(id)];
        final wholeRes = whole ? await ex.render(req(base, lod)) : null;
        final tiles = whole ? const <TileId, ({ui.Image image, int key})>{} : await tilesOf(ex, base, lod, layer.tiles);
        List<LiveTarget> targets() => [
          if (whole)
            LiveTarget(layer.bounds, image: wholeRes!.image)
          else
            for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
        ];
        // 缓存清掉：检查点都不在（会话没备好）
        cache.clear();
        final put = _heal(const Vec2(55, -35));
        var session = await ex.beginLive(req(base, lod), apply: put, targets: targets());
        expect(session.readyToStart, isFalse, reason: '规范空间的检查点不在缓存里');
        final tap = Stroke(id: const NodeId('s_tap'), radius: 14, hardness: 0.8, points: StrokePoints.fromVecs([Vec2(cx - 20, cy + 10)]));
        var promo = await session.commit(tap);
        await promo.coverageStored;
        expect(promo.promoted, isTrue);
        expect(promo.finals, isNotEmpty);
        var want = await cold(put(base, tap), lod, rects);
        for (final e in promo.finals.entries) {
          expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '点一下（whole=$whole）：晋升的 ${e.key} ≠ 冷渲染');
        }
        promo.dispose();

        // 一次更新还在途中时松手：commit 排在它后面，把整笔算最后一次
        final stroke = _walk(96, Vec2(cx + 40, cy - 30), points: 30, radius: 12);
        session = await ex.beginLive(req(base, lod), apply: put, targets: targets());
        (await session.update(_prefix(stroke, 6)))?.dispose();
        final inFlight = session.update(_prefix(stroke, 18));
        final fin = _committed(stroke);
        final committing = session.commit(fin);
        (await inFlight)?.dispose();
        promo = await committing;
        await promo.coverageStored;
        expect(promo.promoted, isTrue);
        want = await cold(put(base, fin), lod, rects);
        expect(promo.finals, isNotEmpty);
        for (final e in promo.finals.entries) {
          expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '途中松手（whole=$whole）：晋升的 ${e.key} ≠ 冷渲染');
        }
        promo.dispose();
        expect(DocRenderExecutor.debugLiveSessions, 0);
        wholeRes?.dispose();
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('笔画走出备好的范围（落笔前估的外圈是 0、笔很大、画到目标的边上）：现扩，每次更新 ≡ 冷渲染，照常晋升', () async {
      final base = docs['retouch']!.copyWith(geometry: docs['crop']!.geometry, develop: docs['develop']!.develop);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      // 目标只是一部分 tile：它们读的那一块比整层小
      final ids = layer.tiles.take(2).toList();
      final tiles = await tilesOf(ex, base, 0, ids);
      final rects = [for (final id in ids) layer.rectOf(id)];
      final put = _heal(const Vec2(120, 90));
      final session = await ex.beginLive(req(base, 0), apply: put, targets: [
        for (final id in ids) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ]);
      await session.prepareAhead();
      final planned = session.debugCanonPlanned.first;
      // 从备好的那一块里面画到它外面（规范层坐标：裁剪的文档里输出层的原点不在 0）
      final from = Vec2(planned.right - 30.0, planned.top + 40.0);
      final stroke = Stroke(
        id: const NodeId('s_live'),
        radius: 26,
        hardness: 0.7,
        points: StrokePoints.fromVecs([for (var i = 0; i < 20; i++) Vec2(from.x + i * 4.0, from.y + i * 3.0)]),
      );
      final screen = _Screen({for (final id in ids) layer.rectOf(id): tiles[id]!.image});
      try {
        for (final have in const [2, 8, 14, 20]) {
          screen.show(await session.update(_prefix(stroke, have)));
          expectSame(await screen.pixels(), await cold(put(base, _prefix(stroke, have)), 0, rects), '修复，走出备好的范围，前 $have 个点');
        }
        expect(session.debugHealExtends, greaterThan(0), reason: '这个用例要走到「现扩」的那条路');
        final fin = _committed(stroke);
        final promo = await session.commit(fin);
        await promo.coverageStored;
        final want = await cold(put(base, fin), 0, rects);
        for (final e in promo.finals.entries) {
          expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '晋升的 ${e.key} ≠ 冷渲染');
        }
        promo.dispose();
      } finally {
        session.cancel();
        screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('涂抹中视口变了（另开会话接着出）、松手时请求的属性对不上（不晋升，规范空间那一侧也不存）', () async {
      final base = docs['retouch']!.copyWith(geometry: docs['crop']!.geometry, develop: docs['develop']!.develop);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final put = _heal(const Vec2(60, -45));
      final stroke = _walk(97, Vec2(cx - 40, cy), points: 60, radius: 10);
      // 先在 L0 的 tile 上画一段，放弃；换成 L1 的基层接着画
      final l0 = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final t0 = await tilesOf(ex, base, 0, l0.tiles);
      var session = await ex.beginLive(req(base, 0), apply: put, targets: [
        for (final id in l0.tiles) LiveTarget(l0.rectOf(id), image: t0[id]!.image, key: t0[id]!.key),
      ]);
      var screen = _Screen({for (final id in l0.tiles) l0.rectOf(id): t0[id]!.image});
      screen.show(await session.update(_prefix(stroke, 20)));
      expectSame(await screen.pixels(), await cold(put(base, _prefix(stroke, 20)), 0, screen.targets.keys), '视口变之前');
      session.cancel();
      screen.dispose();
      final l1 = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final res = await ex.render(req(base, 1));
      session = await ex.beginLive(req(base, 1), apply: put, targets: [LiveTarget(l1.bounds, image: res.image)]);
      screen = _Screen({l1.bounds: res.image});
      try {
        for (final have in const [20, 41, 60]) {
          screen.show(await session.update(_prefix(stroke, have)));
          expectSame(await screen.pixels(), await cold(put(base, _prefix(stroke, have)), 1, [l1.bounds]), '视口变之后，前 $have 个点');
        }
        final entries = cache.length, stored = LiveSession.debugCanonStored, unpromoted = LiveSession.debugUnpromoted;
        // 影响像素的调试开关在会话开着的时候变了（与「全尺寸的像素挂上了」同一类）
        debugDisableDither = true;
        final promo = await session.commit(_committed(stroke));
        await promo.coverageStored;
        expect(promo.promoted, isFalse);
        expect(promo.finals, isEmpty);
        expect(LiveSession.debugUnpromoted, unpromoted + 1);
        expect(LiveSession.debugCanonStored, stored);
        expect(cache.length, entries);
      } finally {
        debugDisableDither = false;
        session.cancel();
        screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('留下来的图栅格化失败（真的失败，debugFailDeferredPass）：会话的调用抛出来，什么都不进缓存', () {
    // 两条栅格化的路径：null = 这个后端自己的（主机、Windows：toImageSync，留下来的图另存；手机：toImage，另存原样
    // 返回）；false = 强制后一条（主机上也走到手机的做法）
    final paths = <bool?>[null, if (!ui.ImageFilter.isShaderFilterSupported) false];
    // 「另存原样返回」的那条路上这项核对默认关着（`LiveSession.checkKeptOnImpeller`）：这一组看的是核对本身，打开
    setUp(() => LiveSession.checkKeptOnImpeller = true);
    tearDown(() {
      LiveSession.checkKeptOnImpeller = false;
      debugUseSyncRaster = null;
      debugFailDeferredPass = null;
    });

    /// 栅格线程把已经交给它的任务都做完（失败要在任务执行过之后才查得出来）。**排在前面的读回不一定都回来了**：
    /// 会话不等的那些核对在 Impeller 上是一次读回（`verifyDeferredPasses`），它可以比这里的读回晚回来
    Future<void> rasterIdle() async {
      final rec = ui.PictureRecorder();
      ui.Canvas(rec);
      final pic = rec.endRecording();
      try {
        final img = await pic.toImage(1, 1);
        await img.toByteData(format: ui.ImageByteFormat.rawRgba);
        img.dispose();
      } finally {
        pic.dispose();
      }
    }

    /// 让栅格线程忙一阵（一个慢的、不等的栅格化任务）：排在它后面的任务这期间不执行。返回的图用完由调用方释放
    /// （先释放的话那个任务就不做了）
    ui.Image blockRaster() {
      final rec = ui.PictureRecorder();
      final c = ui.Canvas(rec);
      final paint = ui.Paint()..imageFilter = ui.ImageFilter.blur(sigmaX: 40, sigmaY: 40);
      for (var i = 0; i < 40; i++) {
        c.drawCircle(ui.Offset(100.0 + 45 * i, 100.0 + 45 * i), 300, paint..color = ui.Color(0xFF000000 + i * 4000));
      }
      final pic = rec.endRecording();
      try {
        return pic.toImageSync(2048, 2048);
      } finally {
        pic.dispose();
      }
    }

    /// [failIn]：
    /// - `frame`：涂抹的最后一帧并出来的 tile 失败，之后松手；
    /// - `patch`：涂抹的最后一帧的补丁失败，之后松手。补丁在画出它的那一帧就并进了目标的图，那时它的栅格化任务还没有
    ///   执行（用例让栅格线程先忙着，[blockRaster]），并出来的那一张自己并不失败。任务抢在并图之前执行了的话，引擎在
    ///   并图录制时就报出来、那一次 `update` 抛：也算查到了；
    /// - `inner`：涂抹的最后一帧里画出补丁的一个中间 pass 失败（补丁之前的那一个），之后松手。用它画出来的补丁自己
    ///   并不失败；
    /// - `fold`：涂抹的最后一帧里折「已经定下来的块」的那个 pass 失败，之后松手。它的结果留到之后的帧；
    /// - `settle`：涂抹中定底图的那一次留下来的图失败——那一帧不等（只排一次核对），核对做完之后的 `update` 抛
    ///   （用例等到它抛为止，不拿别的读回当作「核对做完了」）；
    /// - `commit`：松手时做出来的图失败——tile：这个组件在输出空间的覆盖率；[whole]（目标是整层的一张、按格子定）：
    ///   格子拼成的整张图和整张覆盖率。
    /// 后两种只在「另存原样返回」的那条路上：toImageSync 的路上图一做出来就另存，另存按图的标称尺寸重画一遍，而
    /// 钩子做出来的失败的图标称尺寸不是 pass 的尺寸（钩子的副作用，与要核对的事无关）
    Future<void> run(bool? sync, String failIn, {bool whole = false}) async {
      debugUseSyncRaster = sync;
      final name = '${sync == null ? '后端自己的路径' : '强制 toImage'}，$failIn${whole ? '，整层' : ''}';
      LiveSession.debugSettleAfter = failIn == 'settle' ? 1 : (whole ? 8 : null);
      LiveSession.debugCellEdge = whole ? 96 : null;
      final base = docs['locals']!;
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final tiles = whole ? const <TileId, ({ui.Image image, int key})>{} : await tilesOf(ex, base, 1, layer.tiles);
      final wholeImage = whole ? (await ex.render(req(base, 1))).image : null;
      List<LiveTarget> targets() => whole
          ? [LiveTarget(layer.bounds, image: wholeImage)]
          : [for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key)];
      final rects = [for (final t in targets()) t.rect];
      // `fold`：270 个点是 9 块，前 8 块定下来了：一次 draw 装不下，当场折
      final stroke = _walk(
        31, Vec2(cx - 100, cy - 40), //
        points: failIn == 'fold' ? 270 : 12, radius: 8, within: ui.Rect.fromLTWH(cx - 130, cy - 70, 60, 60),
      );
      final committed = _into()(base, _committed(stroke));
      // 先开一次、画完、放弃：进程里共用的东西、缓存里这一笔要用的检查点（笔尖周围的覆盖率）都在了
      final warm = await ex.beginLive(req(base, 1), apply: _into(), targets: targets());
      (await warm.update(stroke))?.dispose();
      warm.cancel();

      // 要失败的 pass：按尺寸认（并出来的整张图 / 覆盖率是目标那么大，补丁比它小）
      final size = whole ? (layer.bounds.width, layer.bounds.height) : (128, 128);
      // `patch`：按次序认——补丁是那一帧里第一张并图之前的最后一个 pass。先开一个会话照同样的几帧走一遍，记下最后
      // 一帧各个不等的 pass 的尺寸
      int? patchAt;
      if (failIn == 'patch' || failIn == 'inner') {
        final probe = await ex.beginLive(req(base, 1), apply: _into(), targets: targets());
        (await probe.update(_prefix(stroke, 4)))?.dispose();
        (await probe.update(_prefix(stroke, 8)))?.dispose();
        final seen = <(int, int)>[];
        debugFailDeferredPass = (w, h) {
          seen.add((w, h));
          return false;
        };
        (await probe.update(stroke))?.dispose();
        debugFailDeferredPass = null;
        probe.cancel();
        patchAt = seen.indexOf(size) - (failIn == 'inner' ? 2 : 1);
        expect(patchAt, greaterThanOrEqualTo(0), reason: '$name：最后一帧里没有认到补丁（各个 pass：$seen）');
        expect(seen[patchAt], isNot(size), reason: '$name：$seen');
      }
      var armed = false, failed = 0, nth = 0;
      var folds = 0;
      final blockers = <ui.Image>[];
      debugFailDeferredPass = (w, h) {
        if (!armed) return false;
        if (failIn == 'fold') {
          if (failed > 0 || StrokeFold.debugFolds == folds) return false;
          failed++;
          return true;
        }
        if (patchAt != null ? nth++ != patchAt : (w, h) != size) return false;
        failed++;
        // 补丁的栅格化任务排到一个慢的任务后面：并图录制的时候它还没有执行
        if (patchAt != null) blockers.add(blockRaster());
        return true;
      };
      final live = LiveImages();
      try {
        final session = await ex.beginLive(req(base, 1), apply: _into(), targets: targets());
        addTearDown(session.cancel); // 半路失败时不把会话留给后面的用例
        final overlays = <LiveOverlay?>[];
        Object? updateError, commitError;
        overlays.add(await session.update(_prefix(stroke, 4)));
        if (failIn == 'frame' || failIn == 'patch' || failIn == 'inner' || failIn == 'fold') {
          overlays.add(await session.update(_prefix(stroke, 8)));
          folds = StrokeFold.debugFolds;
          armed = true;
          try {
            overlays.add(await session.update(stroke));
          } on ui.PictureRasterizationException {
            // 补丁的任务抢在并图录制之前执行了，引擎在录制时报出来：也是查到了，之后的 commit 照样要抛
            if (failIn == 'frame') rethrow;
          }
          armed = false;
          await rasterIdle();
          for (final b in blockers) {
            b.dispose();
          }
        } else if (failIn == 'settle') {
          armed = true;
          overlays.add(await session.update(_prefix(stroke, 8)));
          armed = false;
          // 等的是那一次核对本身。它是不等的（Impeller 上一次探针读回），做完的结果只从会话的调用看得到：一次一次问，
          // 直到 update 抛出来（等够了还不抛 = 没有查到，下面的断言失败）。原来是等另一次读回（`rasterIdle`）就当作
          // 核对做完了：两次读回谁先回来没有保证——手机上单独连跑这一条，30 遍里 15 遍核对比它晚 2–6 ms 回来，
          // 那一次 update 不抛。头一次问的时候这一笔有新的点，照常出一帧；之后的不出帧，只看会话记没记下失败
          for (var i = 0; i < 200 && updateError == null; i++) {
            await rasterIdle();
            try {
              overlays.add(await session.update(stroke));
            } catch (e) {
              updateError = e;
            }
          }
        } else {
          overlays.add(await session.update(stroke));
          armed = true;
        }
        final entries = cache.length, bytes = cache.bytes;
        LivePromotion? promo;
        try {
          promo = await session.commit(_committed(stroke));
          await promo.coverageStored;
        } catch (e) {
          commitError = e;
        }
        armed = false;
        expect(failed, greaterThan(0), reason: '$name：没有哪个 pass 被弄失败（按尺寸 $size 没认到）');
        // 先看缓存：失败的图按提交后的键放进去的话，这里多出条目
        expect(cache.length, entries, reason: '$name：一张栅格化失败的图留下来了，缓存里却多了条目');
        expect(cache.bytes, bytes, reason: name);
        expect(promo, isNull, reason: '$name：晋升照常交出了结果');
        if (failIn == 'settle') {
          expect(isRasterizationFailure(updateError), isTrue, reason: '$name：定底图之后的那一次 update 应当抛出来（$updateError）');
        }
        expect(isRasterizationFailure(commitError), isTrue, reason: '$name：commit 应当抛出来（$commitError）');
        expect(DocRenderExecutor.debugLiveSessions, 0, reason: name);
        for (final o in overlays) {
          o?.dispose();
        }
        await live.settle();
        expect(live.count, 0, reason: '$name：还有 ${live.count} 个图句柄没有释放\n${live.describe()}');
      } finally {
        live.stop();
        debugFailDeferredPass = null;
      }
      // 之后照常：提交后的文档带缓存渲染 ≡ 冷渲染；再画同样的一笔，照常晋升
      final want = await cold(committed, 1, rects);
      Future<Map<TileRect, Uint8List>> cached() async {
        final out = <TileRect, Uint8List>{};
        if (whole) {
          final res = await ex.render(req(committed, 1));
          out[layer.bounds] = await _pixels(res.image);
          res.dispose();
        } else {
          final got = await tilesOf(ex, committed, 1, layer.tiles);
          for (final id in layer.tiles) {
            out[layer.rectOf(id)] = await _pixels(got[id]!.image);
            got[id]!.image.dispose();
          }
        }
        return out;
      }

      cache.clear();
      final again = await ex.beginLive(req(base, 1), apply: _into(), targets: targets());
      (await again.update(stroke))?.dispose();
      final promo = await again.commit(_committed(stroke));
      await promo.coverageStored;
      expect(promo.promoted, isTrue, reason: name);
      expect(promo.finals, isNotEmpty, reason: name);
      promo.dispose();
      expectSame(await cached(), want, '$name，之后的一笔晋升之后带缓存渲染');
      wholeImage?.dispose();
      for (final t in tiles.values) {
        t.image.dispose();
      }
      cache.clear();
    }

    for (final sync in paths) {
      final path = sync == null ? '后端自己的路径' : '强制 toImage 的路径';
      test('$path：最后一帧并出来的 tile 失败 → commit 抛，缓存里没有它', () => run(sync, 'frame'),
          timeout: const Timeout(Duration(minutes: 20)));
      test('$path：最后一帧的补丁失败（并进了目标的图，那张图自己没有失败）→ commit 抛，缓存里没有它', () => run(sync, 'patch'),
          timeout: const Timeout(Duration(minutes: 20)));
      test('$path：最后一帧里折「已经定下来的块」的那个 pass 失败 → 抛出来，缓存里没有它', () => run(sync, 'fold'),
          timeout: const Timeout(Duration(minutes: 20)));
      test('$path：最后一帧里画出补丁的一个中间 pass 失败（补丁自己没有失败）→ commit 抛，缓存里没有它', () => run(sync, 'inner'),
          timeout: const Timeout(Duration(minutes: 20)));
      if (sync == false || ui.ImageFilter.isShaderFilterSupported) {
        test('$path：涂抹中定底图时留下来的图失败 → 之后的 update 抛，commit 也抛', () => run(sync, 'settle'),
            timeout: const Timeout(Duration(minutes: 20)));
        test('$path：松手时这个组件在输出空间的覆盖率失败 → commit 抛，缓存里没有它', () => run(sync, 'commit'),
            timeout: const Timeout(Duration(minutes: 20)));
        test('$path：松手时格子拼成的整层失败 → commit 抛，缓存里没有它', () => run(sync, 'commit', whole: true),
            timeout: const Timeout(Duration(minutes: 20)));
      }
    }
  });

  test('「另存原样返回」的那条路上留下来的图默认不查：涂抹中不排核对、松手时不等，照常晋升，之后带缓存渲染 ≡ 冷渲染', () async {
    addTearDown(() {
      debugUseSyncRaster = null;
      LiveSession.debugSettleAfter = null;
    });
    // 手机上本来就是这条路；主机、Windows 上强制
    if (!ui.ImageFilter.isShaderFilterSupported) debugUseSyncRaster = false;
    expect(LiveSession.checkKeptOnImpeller, isFalse, reason: '默认值');
    expect(deferredResultsNeedMark, isTrue);
    // 每帧都定一次底图：核对开着的话每一次都排一次
    LiveSession.debugSettleAfter = 1;
    final base = docs['locals']!;
    final cache = newCache();
    final ex = DocRenderExecutor(shaders, cache: cache);
    final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
    final tiles = await tilesOf(ex, base, 1, layer.tiles);
    final targets = [for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key)];
    final stroke = _walk(31, Vec2(cx - 100, cy - 40), points: 12, radius: 8, within: ui.Rect.fromLTWH(cx - 130, cy - 70, 60, 60));
    final committed = _into()(base, _committed(stroke));
    final checks = LiveSession.debugKeptChecks, marks = LiveSession.debugKeptMarks;
    final live = LiveImages();
    try {
      final session = await ex.beginLive(req(base, 1), apply: _into(), targets: targets);
      (await session.update(_prefix(stroke, 4)))?.dispose();
      (await session.update(_prefix(stroke, 8)))?.dispose();
      (await session.update(stroke))?.dispose();
      final promo = await session.commit(_committed(stroke));
      await promo.coverageStored;
      expect(promo.promoted, isTrue);
      expect(promo.finals, isNotEmpty);
      expect(LiveSession.debugKeptMarks, marks, reason: '涂抹中排了核对');
      expect(LiveSession.debugKeptChecks, checks, reason: '松手时等了核对');
      promo.dispose();
      expect(DocRenderExecutor.debugLiveSessions, 0);
      // 会话自己的图都放掉了（留着等核对的那几样在不查时当场释放）：剩下的只有放进缓存的
      cache.clear();
      await live.settle();
      expect(live.count, 0, reason: '还有 ${live.count} 个图句柄没有释放\n${live.describe()}');
    } finally {
      live.stop();
    }
    // 再画一遍，晋升进缓存的 ≡ 冷渲染
    final again = await ex.beginLive(req(base, 1), apply: _into(), targets: targets);
    (await again.update(stroke))?.dispose();
    final promo = await again.commit(_committed(stroke));
    await promo.coverageStored;
    promo.dispose();
    final want = await cold(committed, 1, [for (final id in layer.tiles) layer.rectOf(id)]);
    final got = await tilesOf(ex, committed, 1, layer.tiles);
    final out = <TileRect, Uint8List>{};
    for (final id in layer.tiles) {
      out[layer.rectOf(id)] = await _pixels(got[id]!.image);
      got[id]!.image.dispose();
    }
    expectSame(out, want, '默认不查：晋升之后带缓存渲染');
    for (final t in tiles.values) {
      t.image.dispose();
    }
    cache.clear();
  }, timeout: const Timeout(Duration(minutes: 5)));

  group('请求的属性：晋升按开会话时的请求，对不上就不晋升', () {
    // RAW 的样子：界面上拿着的是金字塔的第 1 层，全尺寸的像素后来才挂上去（从解码缓存取回来的图，
    // `ImageNotifier.requestFullSource` 的解码几秒之后才回来）。文档要重采样：输出 L1 读规范层 L0，比那张图细，
    // 它的内容取决于有没有像素（`DocRenderExecutor.sourceKeyFor`）
    for (final late in [false, true]) {
      test(late ? '像素在涂抹中途才挂上：不晋升，提交后的文档带缓存渲染 ≡ 冷渲染' : '对照：像素一开始就在，照常晋升', () async {
        final px = SourcePixels.copyOf(await _pixels(image), kW, kH);
        final level = await pyramidLevelFromPixels(shaders, px, 1);
        SourcePixels.attach(level, late ? null : px);
        addTearDown(() {
          SourcePixels.attach(level, null);
          level.dispose();
          px.release();
        });
        final src = CanonicalSource(level, sourceOf(kW, kH));
        DocRenderRequest rq(EditDocument d) =>
            DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: src, outputLod: 1);
        final base = withLocals('crop');
        final cache = newCache();
        addTearDown(cache.clear);
        final ex = DocRenderExecutor(shaders, cache: cache);
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
        // 只有基层（适应窗口）：整层的那一张，带着它的内容键
        final shown = await ex.render(rq(base));
        addTearDown(shown.dispose);
        final session = await ex.beginLive(
          rq(base),
          apply: _into(),
          targets: [LiveTarget(layer.bounds, image: shown.image, key: shown.contentKey)],
        );
        final stroke = _walk(31, Vec2(cx - 60, cy), points: 40);
        (await session.update(_prefix(stroke, 20)))?.dispose();
        // 像素到了：挂在同一张图上（源图身份不变）
        if (late) SourcePixels.attach(level, px);
        expect(src.pixels, isNotNull);
        (await session.update(_prefix(stroke, 40)))?.dispose();
        final fin = _committed(stroke);
        final committed = _into()(base, fin);
        final entries = cache.length;
        final promo = await session.commit(fin);
        await promo.coverageStored;
        expect(promo.finals.isEmpty, late, reason: late ? '会话的像素是没有全尺寸时算的：不能按现在的键晋升' : '照常晋升');
        if (late) expect(cache.length, entries, reason: '不晋升：什么都不往缓存里放');
        promo.dispose();
        // 提交后的文档：带缓存与冷渲染
        final before = Map.of(ex.debugNodeRuns);
        final warm = await ex.render(rq(committed));
        if (!late) expect(ex.debugNodeRuns, before, reason: '晋升之后全部命中');
        final cold = await DocRenderExecutor(shaders).render(rq(committed));
        final a = await _pixels(warm.image), b = await _pixels(cold.image);
        warm.dispose();
        cold.dispose();
        expect(listEquals(a, b), isTrue, reason: '提交后的文档带缓存渲染与冷渲染不同（键相同 ≠ 像素相同）');
      }, timeout: const Timeout(Duration(minutes: 10)));
    }

    test('拖动途中的请求（transient）开的会话：检查点、每帧的画面、晋升的键都是拖动途中的', () async {
      // 带降噪、规范层是第 1 层、手里有全尺寸：正式的渲染在全尺寸上降噪再缩小，拖动途中的在这一层上直接降噪
      final base = docs['locals']!.copyWith(
        develop: docs['locals']!.develop.copyWith(denoiseLuma: 60, denoiseColor: 40),
      );
      DocRenderRequest rq(EditDocument d, {required bool transient}) => DocRenderRequest(
        document: d,
        purpose: DocPurpose.viewport,
        source: source,
        outputLod: 1,
        transient: transient,
      );
      Future<Uint8List> whole(DocRenderExecutor e, EditDocument d, {required bool transient}) async {
        final r = await e.render(rq(d, transient: transient));
        try {
          return await _pixels(r.image);
        } finally {
          r.dispose();
        }
      }

      final stroke = _walk(52, Vec2(cx - 60, cy), points: 40);
      final fin = _committed(stroke);
      final committed = _into()(base, fin);
      final coldT = await whole(DocRenderExecutor(shaders), committed, transient: true);
      final coldF = await whole(DocRenderExecutor(shaders), committed, transient: false);
      expect(listEquals(coldT, coldF), isFalse, reason: '两种降噪的做法在这份文档上像素不同（不然量不到东西）');
      final cache = newCache();
      addTearDown(cache.clear);
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final shown = await ex.render(rq(base, transient: true));
      addTearDown(shown.dispose);
      final session = await ex.beginLive(
        rq(base, transient: true),
        apply: _into(),
        targets: [LiveTarget(layer.bounds, image: shown.image, key: shown.contentKey)],
      );
      (await session.update(_prefix(stroke, 20)))?.dispose();
      final last = await session.update(_prefix(stroke, 40));
      expect(listEquals(await _pixels(last!.images[layer.bounds]!), coldT), isTrue, reason: '最后一帧 ≡ 拖动途中的冷渲染');
      last.dispose();
      final promo = await session.commit(fin);
      await promo.coverageStored;
      expect(promo.finals, isNotEmpty);
      promo.dispose();
      // 拖动途中的请求：全部命中，≡ 冷渲染
      final before = Map.of(ex.debugNodeRuns);
      expect(listEquals(await whole(ex, committed, transient: true), coldT), isTrue, reason: '拖动途中的请求');
      expect(ex.debugNodeRuns, before, reason: '晋升进的是拖动途中的键：拖动途中的请求一个节点都不执行');
      // 正式的请求：不能拿到拖动途中的像素
      expect(listEquals(await whole(ex, committed, transient: false), coldF), isTrue, reason: '正式的请求');
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('测试钩子 debugOutputLod 传给会话的每一个请求（每帧的画面、晋升都在那一层上）', () async {
      final base = docs['locals']!;
      DocRenderRequest rq(EditDocument d) =>
          DocRenderRequest(document: d, purpose: DocPurpose.export, source: source, debugOutputLod: 1);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.export, 1);
      Future<Map<TileRect, Uint8List>> tiles(DocRenderExecutor e, EditDocument d) async {
        final out = <TileRect, Uint8List>{};
        final images = <TileId, ui.Image>{};
        await e.renderTiles(rq(d), layer.tiles, (id, img) => images[id] = img);
        for (final en in images.entries) {
          out[layer.rectOf(en.key)] = await _pixels(en.value);
          en.value.dispose();
        }
        return out;
      }

      final cache = newCache();
      addTearDown(cache.clear);
      final ex = DocRenderExecutor(shaders, cache: cache);
      final stroke = _walk(53, Vec2(cx - 60, cy), points: 40);
      final fin = _committed(stroke);
      final committed = _into()(base, fin);
      final session = await ex.beginLive(
        rq(base),
        apply: _into(),
        targets: [for (final id in layer.tiles) LiveTarget(layer.rectOf(id))],
      );
      final screen = _Screen({for (final id in layer.tiles) layer.rectOf(id): null});
      try {
        screen.show(await session.update(_prefix(stroke, 40)));
        final want = await tiles(DocRenderExecutor(shaders), committed);
        expectSame(await screen.pixels(), want, '最后一帧');
        final promo = await session.commit(fin);
        await promo.coverageStored;
        promo.dispose();
        final before = Map.of(ex.debugNodeRuns);
        expectSame(await tiles(ex, committed), want, '晋升之后');
        expect(ex.debugNodeRuns, before, reason: '晋升之后全部命中');
      } finally {
        session.cancel();
        screen.dispose();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  });

  group('笔迹兜底（7b 第四段）', () {
    setUp(() => LiveSession.debugWaitForCoverage = false);

    test('没备好：先出「没备好」，调用方叫了才备；备好之后的那一帧是到目前为止的整笔，之后每一帧 ≡ 冷渲染，晋升照常', () async {
      for (final whole in [false, true]) {
        final lod = whole ? 2 : 1;
        final base = docs['locals']!;
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
        final screen = _Screen({});
        if (whole) {
          final r = await ex.render(req(base, lod));
          screen.targets[layer.bounds] = r.image;
        } else {
          final tiles = await tilesOf(ex, base, lod, layer.tiles);
          for (final e in tiles.entries) {
            screen.targets[layer.rectOf(e.key)] = e.value.image;
          }
        }
        final rects = screen.targets.keys.toList();
        // 落笔前缓存里没有这个组件已提交的覆盖率
        cache.clear();
        final session = await ex.beginLive(
          req(base, lod),
          apply: _into(),
          targets: [for (final r in rects) LiveTarget(r, image: screen.targets[r])],
        );
        final stroke = _walk(43, Vec2(cx - 100, cy), points: 70);
        try {
          final first = await session.update(_prefix(stroke, 6));
          expect(first?.pending, isTrue, reason: '已提交的覆盖率不在手上：这一帧出不来（whole=$whole）');
          expect(session.realShown, isFalse);
          // 又来了一帧：照样出不来。备料由调用方在显示了笔迹的那一帧之后开始（视口），这里直接叫
          expect((await session.update(_prefix(stroke, 12)))?.pending, isTrue);
          expect(session.preparing, isFalse, reason: 'update 不自己开始备');
          final p = session.prepare(_prefix(stroke, 12));
          expect(identical(session.prepare(_prefix(stroke, 12)), p), isTrue, reason: '在备时不重复备');
          await p;
          expect(session.debugPendingFrames, 2);
          expect(session.debugPrepareMs, isNotNull);
          // 备好之后：到目前为止的整笔
          screen.show(await session.update(_prefix(stroke, 20)));
          expect(session.realShown, isTrue);
          expectSame(await screen.pixels(), await cold(_into()(base, _prefix(stroke, 20)), lod, rects), '备好之后的第一帧（whole=$whole）');
          for (final n in [33, 51, 70]) {
            screen.show(await session.update(_prefix(stroke, n)));
            expectSame(await screen.pixels(), await cold(_into()(base, _prefix(stroke, n)), lod, rects), '前 $n 个点（whole=$whole）');
          }
          final fin = _committed(stroke);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          final want = await cold(_into()(base, fin), lod, rects);
          for (final e in promo.finals.entries) {
            expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '晋升的 ${e.key}（whole=$whole）');
          }
          promo.dispose();
        } finally {
          session.cancel();
          screen.dispose();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    /// 目标都画好、缓存清空之后开的会话：已提交的覆盖率一块都没有。[mask]：蒙版提示的整图；[whole]：整层的一张
    Future<({LiveSession session, _Screen screen, List<TileRect> rects})> open(
      DocRenderExecutor ex,
      TileCache cache,
      EditDocument base,
      int lod, {
      bool whole = false,
      bool mask = false,
      bool clear = true,
    }) async {
      final local = mask ? _local : null;
      final layer = DocRenderExecutor.outputLayer(base, mask ? DocPurpose.maskView : DocPurpose.viewport, lod);
      final screen = _Screen({});
      if (whole || mask) {
        screen.targets[layer.bounds] = (await ex.render(req(base, lod, mask: local))).image;
      } else {
        final tiles = await tilesOf(ex, base, lod, layer.tiles);
        for (final e in tiles.entries) {
          screen.targets[layer.rectOf(e.key)] = e.value.image;
        }
      }
      if (clear) cache.clear();
      final rects = screen.targets.keys.toList();
      final session = await ex.beginLive(
        req(base, lod, mask: local),
        apply: _into(),
        targets: [for (final r in rects) LiveTarget(r, image: screen.targets[r])],
      );
      return (session: session, screen: screen, rects: rects);
    }

    for (final (name, lod, whole, mask) in [
      ('tile，L0', 0, false, false),
      ('只有基层，L1', 1, true, false),
      ('蒙版提示，L1', 1, true, true),
    ]) {
      test('出过真实结果之后走出手上那一块（$name）：readyForNext 成立时 update 不现备；prepareNext 之后每一帧 ≡ 冷渲染', () async {
        LiveSession.debugTipMargin = 8;
        final base = docs['locals']!;
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final (:session, :screen, :rects) = await open(ex, cache, base, lod, whole: whole, mask: mask);
        final stroke = _walk(51 + lod, Vec2(cx - 60, cy + 10), points: 80, radius: 18, step: 7);
        final r = math.Random(5);
        try {
          expect(session.readyForNext(_prefix(stroke, 3)), isFalse, reason: '手上一块都没有');
          await session.prepare(_prefix(stroke, 3));
          var n = 3, waited = 0, frame = 0;
          screen.show(await session.update(_prefix(stroke, n)));
          expect(session.realShown, isTrue);
          while (n < stroke.points.length) {
            n = math.min(stroke.points.length, n + 1 + r.nextInt(5));
            final p = _prefix(stroke, n);
            if (!session.readyForNext(p)) {
              waited++;
              final had = session.debugTipBlocks;
              final job = session.prepareNext(p);
              expect(session.preparing, isTrue);
              expect(identical(session.prepareNext(p), job), isTrue, reason: '在备时不重复备');
              expect(session.readyForNext(p), isFalse, reason: '在备');
              await job;
              expect(session.debugTipBlocks, had + 1);
              expect(session.readyForNext(p), isTrue, reason: '前 $n 个点：备好了');
            }
            final had = session.debugTipBlocks;
            screen.show(await session.update(p));
            expect(session.debugTipBlocks, had, reason: '前 $n 个点：update 里又现备了一块');
            final c = await session.debugCompareWithFull();
            if (c != null) expect(c.differing, 0, reason: '前 $n 个点：${c.valid} 与整幅的不同');
            if (++frame % 3 == 0 || n == stroke.points.length) {
              final want = await cold(_into()(base, p), lod, rects, mask: mask ? _local : null);
              expectSame(await screen.pixels(), want, '$name，前 $n 个点');
            }
          }
          expect(waited, greaterThanOrEqualTo(2), reason: '这一笔应当走出过两块');
          final fin = _committed(stroke);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          final want = await cold(_into()(base, fin), lod, rects, mask: mask ? _local : null);
          for (final e in promo.finals.entries) {
            expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '晋升的 ${e.key}');
          }
          promo.dispose();
        } finally {
          session.cancel();
          screen.dispose();
          cache.clear();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
      }, timeout: const Timeout(Duration(minutes: 20)));
    }

    test('整块的已提交覆盖率在手上：readyForNext 一直成立', () async {
      final base = docs['locals']!;
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final (:session, :screen, :rects) = await open(ex, cache, base, 1, whole: true, clear: false);
      final stroke = _walk(61, Vec2(cx - 60, cy + 10), points: 60, radius: 18, step: 7);
      try {
        for (final n in [4, 20, 41, 60]) {
          expect(session.readyForNext(_prefix(stroke, n)), isTrue);
          screen.show(await session.update(_prefix(stroke, n)));
        }
        expect(session.debugTipBlocks, 0);
        expectSame(await screen.pixels(), await cold(_into()(base, stroke), 1, rects), '最后一帧');
      } finally {
        session.cancel();
        screen.dispose();
        cache.clear();
      }
    });

    test('上一笔的覆盖率还在存回去时走出手上那一块：缓存里只差那一笔的块照样能用，不等它存完', () async {
      LiveSession.debugTipMargin = 8;
      final base = docs['locals']!;
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final a = await open(ex, cache, base, 1, whole: true);
      final path = _walk(52, Vec2(cx - 60, cy + 10), points: 80, radius: 18, step: 7);
      final gate = Completer<void>();
      LiveSession? second;
      try {
        // 上一笔：走出过几块；这几块留在缓存里，都还没有它自己
        final prev = _committed(path).copyWith(id: const NodeId('s_prev'));
        for (var n = 4; ; n = math.min(80, n + 4)) {
          final p = _prefix(prev, n);
          if (!a.session.realShown) await a.session.prepare(p);
          if (a.session.realShown && !a.session.readyForNext(p)) await a.session.prepareNext(p);
          a.screen.show(await a.session.update(p));
          if (n == 80) break;
        }
        expect(a.session.debugTipBlocks, greaterThanOrEqualTo(3));
        LiveSession.debugBeforeStore = () => gate.future;
        final promo = await a.session.commit(prev);
        promo.finals.forEach((rect, f) => a.screen.targets[rect] = f.image.clone());
        final doc = _into()(base, prev);
        final s = second = await ex.beginLive(
          req(doc, 1),
          apply: _into(),
          targets: [for (final r in a.rects) LiveTarget(r, image: a.screen.targets[r])],
        );
        // 这一笔走同一条路，细一点：要读的都在那几块里
        final stroke = path.copyWith(radius: 15);
        for (var n = 4; ; n = math.min(80, n + 4)) {
          final p = _prefix(stroke, n);
          expect(n == 4 ? s.readyFor(p) : s.readyForNext(p), isTrue, reason: '前 $n 个点');
          a.screen.show(await s.update(p).timeout(const Duration(seconds: 20)));
          if (n == 80) break;
        }
        expect(gate.isCompleted, isFalse);
        expect(s.debugTipBlocks, 0);
        expectSame(await a.screen.pixels(), await cold(_into()(doc, stroke), 1, a.rects), '上一笔还在存回去');
        gate.complete();
        await promo.coverageStored;
        promo.dispose();
      } finally {
        LiveSession.debugBeforeStore = null;
        if (!gate.isCompleted) gate.complete();
        a.session.cancel();
        second?.cancel();
        a.screen.dispose();
        cache.clear();
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('两个会话在同一层上同时要同一块：只画一次；先画的那个中途关了，另一个自己画', () async {
      LiveSession.debugTipMargin = 8;
      final base = docs['locals']!;
      for (final closeFirst in [false, true]) {
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final a = await open(ex, cache, base, 1);
        final b = await open(ex, cache, base, 1, mask: true);
        final stroke = _walk(52, Vec2(cx - 60, cy + 10), points: 80, radius: 18, step: 7);
        try {
          var n = 3;
          await Future.wait([for (final s in [a, b]) s.session.prepare(_prefix(stroke, n))]);
          for (final s in [a, b]) {
            s.screen.show(await s.session.update(_prefix(stroke, n)));
            expect(s.session.realShown, isTrue);
          }
          while (a.session.readyForNext(_prefix(stroke, n)) || b.session.readyForNext(_prefix(stroke, n))) {
            for (final s in [a, b]) {
              if (s.session.readyForNext(_prefix(stroke, n))) s.screen.show(await s.session.update(_prefix(stroke, n)));
            }
            n++;
          }
          final p = _prefix(stroke, n);
          int blocks() => a.session.debugTipBlocks + b.session.debugTipBlocks;
          final had = blocks();
          final gate = Completer<void>();
          LiveSession.debugWhileDrawing = (_) => gate.future;
          final jobs = [for (final s in [a, b]) s.session.prepareNext(p)];
          await Future<void>.delayed(const Duration(milliseconds: 20));
          expect(LiveSession.debugDrawingBlocks(ex), 1, reason: '后一个等前一个画完，不另画一遍');
          if (closeFirst) a.session.cancel();
          gate.complete();
          await Future.wait(jobs);
          LiveSession.debugWhileDrawing = null;
          expect(LiveSession.debugDrawingBlocks(ex), 0);
          expect(blocks(), had + 1);
          expect(b.session.prepareFailed, isFalse);
          expect(b.session.readyForNext(p), isTrue);
          for (final s in [if (!closeFirst) a, b]) {
            s.screen.show(await s.session.update(p));
            final mask = identical(s, b) ? _local : null;
            expectSame(await s.screen.pixels(), await cold(_into()(base, p), 1, s.rects, mask: mask), '前 $n 个点');
          }
        } finally {
          LiveSession.debugWhileDrawing = null;
          for (final s in [a, b]) {
            s.session.cancel();
            s.screen.dispose();
          }
          cache.clear();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
      }
    }, timeout: const Timeout(Duration(minutes: 10)));

    test('「备好」（readyToStart）⇒ 第一次 update 就是真实结果：检查点、已提交的覆盖率有一样不在手上都不算备好', () async {
      for (final (name, docName, lod, whole) in [
        ('tile L1', 'locals', 1, false),
        ('基层 L2', 'locals', 2, true),
        ('旋转 + 拉直 + 裁剪，tile L0', 'crop', 0, false),
        // 这一笔所在的局部调整另有一个相减的画笔组件：它在输出空间的覆盖率也是检查点
        ('全都有，tile L1', 'rich', 1, false),
      ]) {
        final base = switch (docName) {
          'locals' => docs['locals']!,
          'rich' => rich(),
          _ => withLocals(docName),
        };
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
        final screen = _Screen({});
        if (whole) {
          final r = await ex.render(req(base, lod));
          screen.targets[layer.bounds] = r.image;
        } else {
          final tiles = await tilesOf(ex, base, lod, layer.tiles);
          for (final e in tiles.entries) {
            screen.targets[layer.rectOf(e.key)] = e.value.image;
          }
        }
        final rects = screen.targets.keys.toList();
        Future<LiveSession> open() =>
            ex.beginLive(req(base, lod), apply: _into(), targets: [for (final r in rects) LiveTarget(r, image: screen.targets[r])]);
        // 空闲时的备料：各个目标合起来要读的那一块已提交覆盖率
        Future<void> prewarm() => ex.prewarmCoverage(req(base, lod), layer.tiles, _local);
        // 落在目标边上、笔尖伸到层外面的一笔也算：备好说的是「落在目标上的任何一笔」
        final strokes = [
          _walk(61, Vec2(cx - 60, cy - 10), points: 30),
          _walk(62, Vec2(6, cy), points: 12, radius: 30),
        ];
        try {
          await prewarm();
          // ① 都在手上：备好，第一帧就是真实结果
          for (final stroke in strokes) {
            final s = await open();
            try {
              expect(s.readyToStart, isTrue, reason: '检查点、已提交的覆盖率都在（$name）');
              final o = await s.update(_prefix(stroke, 1));
              expect(o?.pending ?? false, isFalse, reason: '备好了，第一帧却是「没备好」（$name）');
              expect(s.realShown, isTrue, reason: name);
              expect(s.debugTipBlocks, 0, reason: '备好了，第一帧却在笔尖周围现备覆盖率（$name）');
              o?.dispose();
            } finally {
              s.cancel();
            }
          }
          // ② 目标的检查点被淘汰了（`warp` 之后的图；别的组件在输出空间的覆盖率同理）
          for (final kind in [CacheKind.warped, if (docName == 'rich') CacheKind.mask]) {
            cache.clearKind(kind);
            final s = await open();
            try {
              expect(s.readyToStart, isFalse, reason: '${kind.name} 不在缓存里：不算备好（$name）');
              expect((await s.update(_prefix(strokes[0], 1)))?.pending, isTrue, reason: name);
              await s.prepare(_prefix(strokes[0], 1));
              final o = await s.update(_prefix(strokes[0], 6));
              expect(o?.pending ?? false, isFalse, reason: '备完之后（$name）');
              final shown = _Screen(Map.of(screen.targets))..show(o);
              expectSame(
                await shown.pixels(),
                await cold(_into()(base, _prefix(strokes[0], 6)), lod, rects),
                '${kind.name} 现备之后的第一帧（$name）',
              );
              shown.overlay?.dispose();
            } finally {
              s.cancel();
            }
            // 现备的检查点进了缓存：再开的会话又是备好的
            final again = await open();
            try {
              expect(again.readyToStart, isTrue, reason: '${kind.name} 备过之后（$name）');
            } finally {
              again.cancel();
            }
          }
          // ③ 已提交的覆盖率不在缓存里
          cache.clearKind(CacheKind.coverage);
          final s = await open();
          try {
            expect(s.readyToStart, isFalse, reason: '已提交的覆盖率不在缓存里：不算备好（$name）');
            expect((await s.update(_prefix(strokes[0], 1)))?.pending, isTrue, reason: name);
            await prewarm();
            expect(s.readyToStart, isTrue, reason: '备料画好之后（$name）');
            final o = await s.update(_prefix(strokes[0], 6));
            expect(o?.pending ?? false, isFalse, reason: name);
            o?.dispose();
          } finally {
            s.cancel();
          }
          // ④ 目标只是一部分 tile（视口里看得见的那些），备好的覆盖率也只有它们要读的那一块：落在目标边上、笔尖
          //    伸到目标外面的一笔，第一帧照样是真实结果——每帧只画落在目标里的那一部分
          if (docName == 'locals' && !whole) {
            cache.clearKind(CacheKind.coverage);
            final id = layer.tiles.first;
            final r = layer.rectOf(id);
            await ex.prewarmCoverage(req(base, lod), [id], _local);
            final one = await ex.beginLive(req(base, lod), apply: _into(), targets: [LiveTarget(r, image: screen.targets[r])]);
            try {
              expect(one.readyToStart, isTrue, reason: '只有一个 tile 的目标（$name）');
              // 样例文档没有几何：输出层的像素 × 2^lod 就是 C
              final k = (1 << lod).toDouble();
              final edge = strokeOf('s_edge', [Vec2((r.right - 2) * k, (r.top + r.height / 2) * k)], radius: 24);
              final o = await one.update(edge);
              expect(o?.pending ?? false, isFalse, reason: '笔尖伸到目标外面：备好了，第一帧却是「没备好」（$name）');
              expect(one.debugTipBlocks, 0, reason: name);
              final shown = _Screen({r: screen.targets[r]})..show(o);
              expectSame(await shown.pixels(), await cold(_into()(base, edge), lod, [r]), '笔尖伸到目标外面（$name）');
              shown.overlay?.dispose();
            } finally {
              one.cancel();
            }
          }
        } finally {
          screen.dispose();
          cache.clear();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('落笔之前的备料（prepareAhead）：缺检查点的目标合成一批现算、放进缓存，备完算备好；之后每帧 ≡ 冷渲染，晋升照常', () async {
      for (final (name, docName, lod) in [('全都有，tile L1', 'rich', 1), ('旋转 + 拉直 + 裁剪，tile L0', 'crop', 0)]) {
        final base = docName == 'rich' ? rich() : withLocals(docName);
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
        final screen = _Screen({});
        final tiles = await tilesOf(ex, base, lod, layer.tiles);
        for (final e in tiles.entries) {
          screen.targets[layer.rectOf(e.key)] = e.value.image;
        }
        final rects = screen.targets.keys.toList();
        expect(rects.length, greaterThan(2), reason: '要有几个目标（$name）');
        await ex.prewarmCoverage(req(base, lod), layer.tiles, _local);
        // 缓存挤过：各个目标的检查点都不在了
        cache.clearKind(CacheKind.warped);
        cache.clearKind(CacheKind.mask);
        final session = await ex.beginLive(
          req(base, lod),
          apply: _into(),
          targets: [for (final r in rects) LiveTarget(r, image: screen.targets[r])],
        );
        final stroke = _walk(71, Vec2(cx - 80, cy - 20), points: 48);
        try {
          expect(session.debugUnpinnedTargets, rects.length, reason: name);
          expect(session.readyToStart, isFalse, reason: name);
          final keys = session.checkpointKeys;
          expect(keys, isNotEmpty, reason: name);
          expect(keys.any((k) => cache.contains(k.$1, k.$2)), isFalse, reason: '检查点都不在缓存里（$name）');
          final warps = ex.debugNodeRuns[DocNodeKind.geometryWarp] ?? 0;
          final p = session.prepareAhead();
          expect(session.preparing, isTrue);
          expect(session.readyToStart, isFalse, reason: '还在备（$name）');
          expect(identical(session.prepareAhead(), p), isTrue, reason: '在备时不重复备');
          expect(identical(session.prepare(_prefix(stroke, 1)), p), isTrue, reason: '这时落笔：等的就是这一次（$name）');
          await p;
          expect(session.debugUnpinnedTargets, 0, reason: name);
          expect(session.readyToStart, isTrue, reason: '备完算备好（$name）');
          expect((ex.debugNodeRuns[DocNodeKind.geometryWarp] ?? 0) - warps, rects.length, reason: '每个目标 warp 一次（$name）');
          expect(keys.every((k) => cache.contains(k.$1, k.$2)), isTrue, reason: '现算的检查点都进了缓存（$name）');
          expect(session.debugRunLeftovers, 0, reason: '备完之后执行状态里不留这一批的图（$name）');
          await session.prepareAhead();
          expect((ex.debugNodeRuns[DocNodeKind.geometryWarp] ?? 0) - warps, rects.length, reason: '都在手上：不再备（$name）');
          // 备好 ⇒ 第一帧就是真实结果；检查点是合成一批算的，画面照样 ≡ 冷渲染
          for (final n in [1, 9, 24, 48]) {
            final o = await session.update(_prefix(stroke, n));
            expect(o?.pending ?? false, isFalse, reason: '前 $n 个点（$name）');
            screen.show(o);
            expectSame(await screen.pixels(), await cold(_into()(base, _prefix(stroke, n)), lod, rects), '前 $n 个点（$name）');
          }
          expect(session.debugPendingFrames, 0, reason: name);
          final fin = _committed(stroke);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          final want = await cold(_into()(base, fin), lod, rects);
          for (final e in promo.finals.entries) {
            expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '晋升的 ${e.key}（$name）');
          }
          promo.dispose();
          // 再开的会话：检查点从缓存取，不用备
          final again = await ex.beginLive(
            req(_into()(base, fin), lod),
            apply: _into(),
            targets: [for (final r in rects) LiveTarget(r)],
          );
          expect(again.debugUnpinnedTargets, 0, reason: '检查点在缓存里（$name）');
          again.cancel();
        } finally {
          session.cancel();
          screen.dispose();
          cache.clear();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
      }
    }, timeout: const Timeout(Duration(minutes: 20)));

    // 上一笔松手之后覆盖率还在存回去（`LivePromotion.coverageStored`）：下一笔的会话不等它——手头是落笔前的那一版，
    // 差着的那一笔每帧接着画上去
    for (final whole in [false, true]) {
      test('上一笔的覆盖率还在存回去时开下一笔的会话（${whole ? '基层 L1' : 'tile L0'}）：不等它就备好，每帧 ≡ 冷渲染；'
          '存完之后换成画全的那一块', () async {
        final gates = [Completer<void>(), Completer<void>()];
        var stores = 0;
        LiveSession.debugBeforeStore = () => gates[stores++].future;
        addTearDown(() {
          LiveSession.debugBeforeStore = null;
          for (final g in gates) {
            if (!g.isCompleted) g.complete();
          }
        });
        final lod = whole ? 1 : 0;
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final base = docs['locals']!;
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
        final screen = _Screen({});
        // 画面换成 [d] 带缓存渲染出来的各个目标
        Future<void> showDoc(EditDocument d) async {
          screen.dispose();
          screen.targets.clear();
          if (whole) {
            screen.targets[layer.bounds] = (await ex.render(req(d, lod))).image;
          } else {
            final tiles = await tilesOf(ex, d, lod, layer.tiles);
            for (final e in tiles.entries) {
              screen.targets[layer.rectOf(e.key)] = e.value.image;
            }
          }
        }

        final sessions = <LiveSession>[];
        Future<LiveSession> begin(EditDocument d) async {
          final s = await ex.beginLive(
            req(d, lod),
            apply: _into(),
            targets: [for (final e in screen.targets.entries) LiveTarget(e.key, image: e.value)],
          );
          sessions.add(s);
          return s;
        }

        // 画到 [stroke] 的前几个点：每一帧都是真实结果、≡ 冷渲染
        Future<void> frames(LiveSession s, EditDocument on, Stroke stroke, List<int> counts, String where) async {
          for (final n in counts) {
            final o = await s.update(_prefix(stroke, n));
            expect(o?.pending ?? false, isFalse, reason: '$where，前 $n 个点：应当是真实结果');
            screen.show(o);
            expectSame(
              await screen.pixels(),
              await cold(_into()(on, _prefix(stroke, n)), lod, screen.targets.keys),
              '$where，前 $n 个点',
            );
          }
        }

        Future<void> sameAsFull(LiveSession s, String where) async {
          final c = await s.debugCompareWithFull();
          expect(c, isNotNull, reason: '$where：手头没有已提交的覆盖率');
          expect(c!.differing, 0, reason: '$where：手头的那一块 ${c.valid}（接上差着的笔画）与从头画的不同');
        }

        try {
          await showDoc(base);
          await ex.prewarmCoverage(req(base, lod), layer.tiles, _local);
          // 第一笔：照常画完、松手，存回去的那一段停住
          final s1 = _walk(91, Vec2(cx - 70, cy - 10), points: 40).copyWith(id: const NodeId('s_behind_1'));
          final a = await begin(base);
          expect(a.readyToStart, isTrue, reason: '第一笔：已提交的覆盖率备过');
          expect(a.debugBaseBehind, 0);
          await frames(a, base, s1, const [1, 20, 40], '第一笔');
          final f1 = _committed(s1);
          final promo1 = await a.commit(f1);
          final stored1 = promo1.coverageStored;
          promo1.dispose();
          final d1 = _into()(base, f1);
          await showDoc(d1);

          // 第二笔的会话：缓存里只有差着第一笔的那一块
          final s2 = _walk(92, Vec2(cx - 20, cy + 15), points: 40).copyWith(id: const NodeId('s_behind_2'));
          final b = await begin(d1);
          expect(stores, 1, reason: '第一笔存回去的那一段应当停在测试的闸上');
          expect(b.readyToStart, isTrue, reason: '上一笔的覆盖率还在存回去：下一笔应当不等它就备好');
          expect(b.debugBaseBehind, 1, reason: '手头的那一块差着上一笔');
          await sameAsFull(b, '第二笔落笔前');
          await frames(b, d1, s2, const [1, 15], '第二笔（上一笔还在存）');
          // 画到一半上一笔存完了：这一笔接着用手头的那一块
          gates[0].complete();
          await stored1;
          expect(b.debugBaseBehind, 1);
          await frames(b, d1, s2, const [28, 40], '第二笔（上一笔存完之后）');
          expect(b.debugPendingFrames, 0);
          expect(b.debugTipBlocks, 0, reason: '第二笔不该现备覆盖率');
          final f2 = _committed(s2);
          final promo2 = await b.commit(f2);
          final stored2 = promo2.coverageStored;
          promo2.dispose();
          final d2 = _into()(d1, f2);
          await showDoc(d2);

          // 第三笔的会话开在第二笔存回去的途中；存完之后、落笔之前换成画全的那一块
          final c = await begin(d2);
          expect(stores, 2);
          expect(c.readyToStart, isTrue, reason: '第二笔的覆盖率还在存回去：第三笔应当不等它就备好');
          expect(c.debugBaseBehind, 1);
          gates[1].complete();
          await stored2;
          expect(c.readyToStart, isTrue);
          expect(c.debugBaseBehind, 0, reason: '存完之后、落笔之前应当换成画全的那一块');
          await sameAsFull(c, '两笔存回去之后');
          final s3 = _walk(93, Vec2(cx - 50, cy + 5), points: 24).copyWith(id: const NodeId('s_behind_3'));
          await frames(c, d2, s3, const [1, 24], '第三笔');
          expect(c.debugTipBlocks, 0, reason: '第三笔不该现备覆盖率');
        } finally {
          for (final s in sessions) {
            s.cancel();
          }
          screen.dispose();
          cache.clear();
        }
        expect(DocRenderExecutor.debugLiveSessions, 0);
      }, timeout: const Timeout(Duration(minutes: 20)));
    }
  });

  group('恢复历史画面：途中 ≡ 前缀的冷渲染，最后一帧 ≡ 提交后，晋升之后全部命中；快照的画面是会话拿着的检查点', () {
    const hist = NodeId('h_s'), early = NodeId('h_e');
    const param = NodeId('l_p'), paramComp = NodeId('c_p');
    const twenty = Timeout(Duration(minutes: 20));

    tearDown(() {
      DocRenderExecutor.debugHistoryCropCell = null;
      DocRenderExecutor.debugSplitSnapshot = null;
    });

    RetouchStroke cloneOf(String id, List<Vec2> pts, Vec2 offset, {double radius = 24}) => RetouchStroke(
      stroke: strokeOf(id, pts, radius: radius, hardness: 0.7),
      toolId: 'clone',
      toolVersion: 1,
      data: OffsetToolData(offset),
    );

    RetouchStack retouch(bool both) {
      var d = EditDocument(source: sourceOf(kW, kH)).appendRetouchStroke(
        cloneOf('s_k1', const [Vec2(300, 200), Vec2(380, 240)], const Vec2(140, 40)),
        newLayerId: const NodeId('r_clone'),
      );
      if (both) {
        d = d.appendRetouchStroke(
          cloneOf('s_k2', const [Vec2(560, 380), Vec2(600, 400)], const Vec2(-90, -60), radius: 18),
        );
      }
      return d.retouch;
    }

    LocalAdjustment own(bool both) => localOf(param.value, [
      BrushComponent(
        id: paramComp,
        strokes: [
          strokeOf('s_p1', const [Vec2(60, 260), Vec2(700, 240)], radius: 50),
          if (both) strokeOf('s_p2', const [Vec2(100, 200), Vec2(140, 220)], radius: 25),
        ],
      ),
    ], const {'saturation': 60});

    final retouchBoth = retouch(true), retouchOne = retouch(false);

    /// 快照 [kind]：a 只差调色；b 还带降噪；c 少第二笔仿制、参数局部调整少第二笔。[nested]：快照里还有一个恢复
    /// 历史画面，引用更早的快照
    HistorySnapshot snapshot(String kind, {bool nested = false}) => HistorySnapshot(
      label: 's',
      at: DateTime.utc(2026, 3, 1),
      fromRevision: 2,
      develop: DevelopParams(exposure: -0.4, contrast: 20, denoiseLuma: kind == 'b' ? 30 : 0),
      retouch: kind == 'c' ? retouchOne : retouchBoth,
      locals: [
        own(kind != 'c'),
        if (nested)
          LocalAdjustment(
            id: const NodeId('l_n'),
            components: [
              BrushComponent(
                id: const NodeId('c_n'),
                strokes: [strokeOf('s_n', const [Vec2(100, 100), Vec2(700, 420)], radius: 130)],
              ),
            ],
            effect: const HistoryRestoreEffect(early),
          ),
      ],
    );

    /// 快照 a，调色多用一个 LUT 文件
    HistorySnapshot withLut(TestLut lut) {
      final plain = snapshot('a');
      return HistorySnapshot(
        label: plain.label,
        at: plain.at,
        fromRevision: plain.fromRevision,
        develop: plain.develop.copyWith(lutNameA: lut.name),
        retouch: plain.retouch,
        locals: plain.locals,
      );
    }

    final earlier = HistorySnapshot(
      label: 'e',
      at: DateTime.utc(2026, 1, 1),
      fromRevision: 1,
      develop: const DevelopParams(exposure: -1.5, saturation: -40),
    );

    /// 当前文档：调色、两笔仿制、一个参数局部调整、恢复历史画面的局部调整 [_local]（画笔组件 [_comp]，已经有一笔）。
    /// [restore] 为 false：没有那个局部调整，快照也还不在文档里。[range]：那个局部调整的画笔后面再加一个相交的
    /// 明亮度范围；[invert]：那个局部调整反相
    EditDocument doc(
      String kind, {
      bool nested = false,
      DocumentGeometry? geometry,
      double sharpen = 0,
      bool restore = true,
      bool range = false,
      bool invert = false,
    }) => EditDocument(
      source: sourceOf(kW, kH),
      develop: DevelopParams(exposure: 0.3, sharpenAmount: sharpen, sharpenRadius: 1.2),
      geometry: geometry ?? const DocumentGeometry(),
      retouch: retouchBoth,
      locals: [
        own(true),
        if (restore)
          LocalAdjustment(
            id: _local,
            components: [
              BrushComponent(
                id: _comp,
                strokes: [strokeOf('s_h1', [Vec2(cx - 150, cy - 60), Vec2(cx - 60, cy + 10)], radius: 40)],
              ),
              if (range)
                const LuminanceRangeComponent(
                  id: NodeId('c_lum'),
                  op: MaskOp.intersect,
                  curve: LumCustomCurve(lo: 0.52, hi: 0.57, feather: 0.05),
                ),
            ],
            invert: invert,
            effect: const HistoryRestoreEffect(hist),
          ),
      ],
      snapshots: restore ? {hist: snapshot(kind, nested: nested), if (nested) early: earlier} : const {},
    );

    /// [d] 的恢复历史画面的蒙版（整层，每像素一个字节）
    Future<Uint8List> maskOf(EditDocument d, int lod) async {
      final bounds = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, lod).bounds;
      final px = (await cold(d, lod, [bounds], mask: _local))[bounds]!;
      return Uint8List.fromList([for (var i = 0; i < px.length; i += 4) px[i]]);
    }

    /// 前提：画笔盖满的地方，明亮度范围让蒙版取到 0、中间值、1
    Future<void> expectRanged(EditDocument d, int lod) async {
      final mask = await maskOf(d, lod);
      final brush = await maskOf(
        d.updateLocal(_local, (l) => l.copyWith(components: [...l.components.whereType<BrushComponent>()])),
        lod,
      );
      var zero = 0, mid = 0, one = 0;
      for (var i = 0; i < mask.length; i++) {
        if (brush[i] != 255) continue;
        mask[i] == 0 ? zero++ : (mask[i] == 255 ? one++ : mid++);
      }
      expect([zero, mid, one], everyElement(greaterThan(50)), reason: '蒙版里 0 / 中间值 / 1 的像素数');
    }

    /// 第一帧之后（那时检查点都备好了）的每一帧：不建子执行状态，子图一个矩形都不算
    ({void Function(DocRenderExecutor) executor, Future<void> Function(int, LiveSession) onFrame}) noSubGraph() {
      late DocRenderExecutor ex;
      var runs = 0, rects = 0;
      return (
        executor: (e) => ex = e,
        onFrame: (frame, s) async {
          if (frame > 1) {
            expect(ex.debugSnapshotRuns, runs, reason: '第 $frame 帧建了子执行状态');
            expect(ex.debugSnapshotRects, rects, reason: '第 $frame 帧算了快照的画面');
          }
          runs = ex.debugSnapshotRuns;
          rects = ex.debugSnapshotRects;
        },
      );
    }

    test('只差调色的快照，tile，L0：画进恢复历史画面的蒙版', () async {
      final hook = noSubGraph();
      final r = await scenario(
        '只差调色',
        base: doc('a'),
        stroke: _walk(3, Vec2(cx + 40, cy - 30)),
        lod: 0,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
      expect(r.frames, greaterThan(10));
    }, timeout: twenty);

    test('快照带降噪，只有基层，L1：擦', () async {
      final hook = noSubGraph();
      await scenario(
        '带降噪',
        base: doc('b'),
        stroke: _walk(5, Vec2(cx - 120, cy - 40), mode: StrokeMode.erase, radius: 18),
        lod: 1,
        whole: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('快照少一笔仿制和一笔画笔，拉直 + 锐化，tile，L0', () async {
      final hook = noSubGraph();
      await scenario(
        '少两笔',
        base: doc('c', geometry: const DocumentGeometry(orient: OrientGeometry(straighten: 2)), sharpen: 60),
        stroke: _walk(8, Vec2(cx + 150, cy + 80), radius: 16),
        lod: 0,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('快照里还有恢复历史画面，tile，L1', () async {
      final hook = noSubGraph();
      await scenario(
        '嵌套',
        base: doc('a', nested: true),
        stroke: _walk(9, Vec2(cx - 40, cy + 70)),
        lod: 1,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    for (final prepared in [false, true]) {
      test('这一笔新建恢复历史画面的局部调整、把快照一起写进文档：${prepared ? '底图落笔前备好' : '第一帧整块重画'}，之后照常', () async {
        final snap = snapshot('c');
        final hook = noSubGraph();
        var full = 0;
        await scenario(
          '新建',
          base: doc('c', restore: false),
          stroke: _walk(12, Vec2(cx - 60, cy - 10)),
          lod: 0,
          expectRebase: true,
          executor: hook.executor,
          onFrame: hook.onFrame,
          apply: (d, s) {
            final next = d.snapshots.containsKey(hist) ? d : d.withSnapshot(hist, snap);
            if (next.localById(_local) != null) return _into()(next, s);
            return next.addLocal(
              LocalAdjustment(
                id: _local,
                components: [BrushComponent(id: _comp, strokes: [s])],
                effect: const HistoryRestoreEffect(hist),
              ),
            );
          },
          beforeFrames: (s) async {
            if (!prepared) return;
            await s.prepareAhead();
            await s.prepareUnderlays();
            expect(s.lacksUnderlays, isFalse);
            full = s.debugFullTargets;
          },
          afterFrames: (s) async {
            expect(s.debugFullTargets, prepared ? full : greaterThan(0));
            expect(s.debugPatches, greaterThan(10), reason: '第一帧之后是补丁');
          },
        );
      }, timeout: twenty);
    }

    for (final whole in [false, true]) {
      test('带恢复历史画面的文档里画参数画笔（${whole ? '只有基层、快照的画面按格子算' : 'tile'}）', () async {
        if (whole) {
          DocRenderExecutor.debugHistoryCropCell = 64;
          DocRenderExecutor.debugSplitSnapshot = true;
        }
        final hook = noSubGraph();
        await scenario(
          '参数画笔',
          base: doc('c', sharpen: whole ? 0 : 40),
          stroke: _walk(14, Vec2(cx - 130, cy - 50), radius: 20),
          lod: whole ? 1 : 0,
          whole: whole,
          apply: _into(param, paramComp),
          executor: hook.executor,
          onFrame: hook.onFrame,
        );
      }, timeout: twenty);
    }

    test('带恢复历史画面的文档里画仿制', () async {
      final hook = noSubGraph();
      await scenario(
        '仿制',
        base: doc('a'),
        stroke: _walk(15, Vec2(cx - 140, cy - 30), radius: 14, points: 60),
        lod: 0,
        apply: _clone(const Vec2(90, -40)),
        retouch: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('带恢复历史画面的文档里画修复', () async {
      final hook = noSubGraph();
      await scenario(
        '修复',
        base: doc('a'),
        stroke: _walk(36, Vec2(cx - 140, cy - 30), radius: 14, points: 60),
        lod: 0,
        apply: _heal(const Vec2(90, -40)),
        retouch: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('带恢复历史画面的文档里画历史记录画笔，两样用同一个快照', () async {
      // 快照里没有第二笔仿制：历史记录画笔在那里画得出东西；恢复历史画面的蒙版也盖着那里
      final base = _into()(
        doc('c'),
        strokeOf('s_h2', const [Vec2(540, 360), Vec2(620, 410)], radius: 30, hardness: 0.5),
      );
      final put = _history(hist, null);
      final stroke = _walk(37, const Vec2(560, 380), radius: 14, points: 60);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      expect(
        listEquals(
          (await cold(base, 0, [layer.bounds]))[layer.bounds],
          (await cold(put(base, stroke), 0, [layer.bounds]))[layer.bounds],
        ),
        isFalse,
        reason: '这一笔应当看得出来',
      );
      final hook = noSubGraph();
      await scenario(
        '历史记录画笔',
        base: base,
        stroke: stroke,
        lod: 0,
        apply: put,
        retouch: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('蒙版是画笔和明亮度范围相交：画它前面的参数画笔，tile，L0', () async {
      final base = doc('a', range: true);
      final stroke = _walk(31, Vec2(cx - 130, cy - 50), radius: 20);
      await expectRanged(_into(param, paramComp)(base, stroke), 0);
      final hook = noSubGraph();
      await scenario(
        '明亮度范围，参数画笔',
        base: base,
        stroke: stroke,
        lod: 0,
        apply: _into(param, paramComp),
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('蒙版是画笔和明亮度范围相交：画仿制，蒙版每帧跟着变，只有基层，L1', () async {
      DocRenderExecutor.debugHistoryCropCell = 64;
      DocRenderExecutor.debugSplitSnapshot = true;
      final base = doc('c', range: true);
      final put = _clone(const Vec2(170, 90));
      final stroke = _walk(32, Vec2(cx - 140, cy - 40), radius: 18, points: 60);
      final after = put(base, stroke);
      await expectRanged(after, 1);
      final before = await maskOf(base, 1), then = await maskOf(after, 1);
      expect([for (var i = 0; i < then.length; i++) if (then[i] != before[i]) i].length, greaterThan(100),
          reason: '这一笔应当改了蒙版');
      final hook = noSubGraph();
      await scenario(
        '明亮度范围，仿制',
        base: base,
        stroke: stroke,
        lod: 1,
        whole: true,
        apply: put,
        retouch: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('蒙版是画笔和明亮度范围相交：画进它自己，tile，L0', () async {
      final base = doc('b', range: true);
      final stroke = _walk(33, Vec2(cx + 40, cy - 30), radius: 18);
      await expectRanged(_into()(base, stroke), 0);
      final hook = noSubGraph();
      await scenario(
        '明亮度范围，画进自己',
        base: base,
        stroke: stroke,
        lod: 0,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('蒙版多到要分组折叠（相减的画笔、第四张覆盖率、明亮度范围在第一组）：画进它自己，tile，L0', () async {
      BrushComponent more(String id, List<Vec2> pts, {MaskOp op = MaskOp.add, double opacity = 1}) =>
          BrushComponent(id: NodeId(id), op: op, opacity: opacity, strokes: [strokeOf('s_$id', pts, radius: 30)]);
      final base = doc('c', range: true).updateLocal(
        _local,
        (l) => l.copyWith(
          components: [
            ...l.components,
            more('c_m1', [Vec2(cx + 20, cy - 40), Vec2(cx + 160, cy + 40)]),
            more('c_m2', [Vec2(cx - 120, cy - 40), Vec2(cx + 80, cy - 20)], op: MaskOp.subtract, opacity: 0.7),
            more('c_m3', [Vec2(cx + 60, cy + 60), Vec2(cx + 200, cy + 90)]),
          ],
        ),
      );
      expect(maskFoldGroups(base.localById(_local)!.components), hasLength(2));
      await expectRanged(base, 0);
      final hook = noSubGraph();
      await scenario(
        '分组折叠',
        base: base,
        stroke: _walk(38, Vec2(cx + 10, cy - 40), radius: 24),
        lod: 0,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('涂抹中视口变了：另开的会话从缓存取快照的画面、接着出，每一段 ≡ 冷渲染', () async {
      final base = doc('c');
      final put = _into();
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final stroke = _walk(39, Vec2(cx - 60, cy - 20), radius: 18);
      LiveSession? session;
      _Screen? screen;
      Future<void> segment(int lod, bool Function(TileId t) pick, int from, int to) async {
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, lod);
        final ids = [for (final t in layer.tiles) if (pick(t)) t];
        final tiles = await tilesOf(ex, base, lod, ids);
        final shown = screen = _Screen({for (final id in ids) layer.rectOf(id): tiles[id]!.image});
        final s = session = await ex.beginLive(req(base, lod), apply: put, targets: [
          for (final id in ids) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
        ]);
        for (var have = from; have <= to; have += 3) {
          shown.show(await s.update(_prefix(stroke, have)));
        }
        expectSame(await shown.pixels(), await cold(put(base, _prefix(stroke, to)), lod, shown.targets.keys), '到第 $to 个点');
      }

      try {
        await segment(0, (t) => t.ix <= 3, 3, 30);
        session!.cancel();
        screen!.dispose();
        await segment(1, (_) => true, 33, 60);
        session!.cancel();
        screen!.dispose();
        // 回到看过的那一层：快照的画面都在缓存里
        final rects = ex.debugSnapshotRects;
        await segment(0, (t) => t.ix <= 3, 63, 90);
        expect(ex.debugSnapshotRects, rects);
        final promo = await session!.commit(_committed(stroke));
        await promo.coverageStored;
        expect(promo.finals, isNotEmpty);
        promo.dispose();
      } finally {
        session?.cancel();
        screen?.dispose();
        cache.clear();
      }
    }, timeout: twenty);

    /// 前提：反相之后大半个画面在蒙版里，画笔盖满的地方是 0
    Future<void> expectInverted(EditDocument d, int lod) async {
      final mask = await maskOf(d, lod);
      expect(mask.where((v) => v == 255).length, greaterThan(mask.length ~/ 2));
      expect(mask.where((v) => v == 0).length, greaterThan(100));
    }

    test('反相：画仿制，没有画笔的 tile 也读快照的画面，tile，L0', () async {
      // 比 tile 小的格子：外包按格子找
      DocRenderExecutor.debugHistoryCropCell = 32;
      final base = doc('a', invert: true);
      final put = _clone(const Vec2(90, -40));
      final stroke = _walk(34, Vec2(cx - 140, cy - 30), radius: 14, points: 60);
      await expectInverted(put(base, stroke), 0);
      final hook = noSubGraph();
      await scenario(
        '反相，仿制',
        base: base,
        stroke: stroke,
        lod: 0,
        apply: put,
        retouch: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('反相：画进它自己，只有基层，L1', () async {
      final base = doc('c', invert: true);
      final stroke = _walk(35, Vec2(cx + 40, cy + 20), radius: 20);
      await expectInverted(_into()(base, stroke), 1);
      final hook = noSubGraph();
      await scenario(
        '反相，画进自己',
        base: base,
        stroke: stroke,
        lod: 1,
        whole: true,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
    }, timeout: twenty);

    test('快照的画面不在手上时不算备好；备好之后留在缓存里，重开的会话只从缓存取', () async {
      final base = doc('c');
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final tiles = await tilesOf(ex, base, 0, layer.tiles);
      final targets = [
        for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
      ];
      final running = DocRenderExecutor.debugLiveRuns;
      final session = await ex.beginLive(req(base, 0), apply: _into(), targets: targets);
      LiveSession? again;
      try {
        // 已有的那一笔没有碰到的 tile 上没有算过快照的画面
        expect(session.debugUnpinnedTargets, inExclusiveRange(0, targets.length));
        expect(session.readyToStart, isFalse);
        expect(session.needsPrepare, isTrue);
        final rects = ex.debugSnapshotRects;
        await session.prepareAhead();
        expect(ex.debugSnapshotRects, greaterThan(rects));
        expect(session.debugUnpinnedTargets, 0);
        expect(session.needsPrepare, isFalse);
        final held = [for (final k in session.checkpointKeys) if (k.$1 == CacheKind.snapshot) k];
        expect(held.where((k) => cache.contains(k.$1, k.$2)).length, greaterThanOrEqualTo(targets.length));
        expect(session.debugRunLeftovers, 0);
        expect(DocRenderExecutor.debugLiveRuns, running, reason: '备好了等落笔的会话（连同它的子执行状态）不算在进行的渲染');

        final runs = ex.debugSnapshotRuns, before = ex.debugSnapshotRects;
        final stroke = _walk(21, Vec2(cx + 150, cy + 90));
        final screen = _Screen({for (final t in targets) t.rect: t.image!.clone()});
        try {
          for (var have = 3; have <= stroke.points.length; have += 3) {
            screen.show(await session.update(_prefix(stroke, have)));
          }
          expect(session.realShown, isTrue);
          expectSame(
            await screen.pixels(),
            await cold(_into()(base, stroke), 0, screen.targets.keys),
            '备好之后画的一笔',
          );
        } finally {
          screen.dispose();
        }
        expect(ex.debugSnapshotRuns, runs);
        expect(ex.debugSnapshotRects, before);
        session.cancel();

        again = await ex.beginLive(req(base, 0), apply: _into(), targets: [for (final t in targets) LiveTarget(t.rect)]);
        expect(again.debugUnpinnedTargets, 0, reason: '重开的会话只从缓存取');
        expect(ex.debugSnapshotRects, before);
      } finally {
        session.cancel();
        again?.cancel();
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
      expect(DocRenderExecutor.debugLiveSessions, 0);
      expect(DocRenderExecutor.debugLiveRuns, running);
    }, timeout: twenty);

    test('松手补帧正在备检查点时又叫了 prepareAhead：等同一次，每样只算一遍', () async {
      final base = doc('c');
      final stroke = _walk(40, Vec2(cx - 60, cy - 10), points: 40);
      final committed = _committed(stroke);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final want = await cold(_into()(base, committed), 0, [for (final id in layer.tiles) layer.rectOf(id)]);

      /// 检查点一样都没备就松手；[again]：补帧的备料走到第一个检查点时再叫一次 prepareAhead
      Future<({Map<DocNodeKind, int> runs, int rects, int strokes, bool? preparing})> release({required bool again}) async {
        final cache = newCache();
        final ex = DocRenderExecutor(shaders, cache: cache);
        final tiles = await tilesOf(ex, base, 0, layer.tiles);
        cache.clear();
        final live = LiveImages(traces: true);
        bool? preparing;
        Future<void>? second;
        try {
          final session = await ex.beginLive(req(base, 0), apply: _into(), targets: [
            for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
          ]);
          expect(session.debugUnpinnedTargets, layer.tiles.length, reason: '前提：检查点都还没备');
          final runs = Map.of(ex.debugNodeRuns), rects = ex.debugSnapshotRects, strokes = ex.debugStrokesDrawn;
          if (again) {
            DocRenderExecutor.debugStepDelay = () async {
              if (second != null) return;
              preparing = session.preparing;
              // 不在这里等它：它等的就是正停在这个检查点上的那一次
              second = session.prepareAhead();
            };
          }
          final promo = await session.commit(committed);
          DocRenderExecutor.debugStepDelay = null;
          await second;
          await promo.coverageStored;
          for (final e in promo.finals.entries) {
            expect(listEquals(await _pixels(e.value.image), want[e.key]), isTrue, reason: '晋升的 ${e.key} ≡ 冷渲染');
          }
          expect(promo.finals, isNotEmpty);
          promo.dispose();
          cache.clear();
          await live.settle();
          expect(live.count, 0, reason: live.describe());
          return (
            runs: {for (final e in ex.debugNodeRuns.entries) e.key: e.value - (runs[e.key] ?? 0)},
            rects: ex.debugSnapshotRects - rects,
            strokes: ex.debugStrokesDrawn - strokes,
            preparing: preparing,
          );
        } finally {
          DocRenderExecutor.debugStepDelay = null;
          live.stop();
          for (final t in tiles.values) {
            t.image.dispose();
          }
          cache.clear();
        }
      }

      final once = await release(again: false);
      expect(once.rects, greaterThan(0));
      final twice = await release(again: true);
      expect(twice.preparing, isTrue, reason: '补帧的备料应当算作正在备');
      expect(twice.runs, once.runs);
      expect(twice.rects, once.rects);
      expect(twice.strokes, once.strokes);
      expect(DocRenderExecutor.debugLiveSessions, 0);
    }, timeout: twenty);

    test('松手补帧的备料出错：错从 commit 出来，等同一次的 prepareAhead 不带错', () async {
      final base = doc('a');
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final live = LiveImages(traces: true);
      Future<void>? second;
      addTearDown(() => DocRenderExecutor.debugStepDelay = null);
      try {
        final session = await ex.beginLive(req(base, 0), apply: _into(), targets: [
          for (final id in layer.tiles) LiveTarget(layer.rectOf(id)),
        ]);
        expect(session.needsPrepare, isTrue);
        DocRenderExecutor.debugStepDelay = () async {
          if (second != null) return;
          second = session.prepareAhead();
          throw StateError('备料出错');
        };
        await expectLater(session.commit(_walk(41, Vec2(cx, cy), points: 10)), throwsStateError);
        DocRenderExecutor.debugStepDelay = null;
        expect(second, isNotNull);
        await second;
        expect(session.preparing, isFalse);
        expect(session.prepareFailed, isFalse);
        expect(DocRenderExecutor.debugLiveSessions, 0);
        cache.clear();
        await live.settle();
        expect(live.count, 0, reason: live.describe());
      } finally {
        live.stop();
        cache.clear();
      }
    }, timeout: twenty);

    test('键的计算器按矩形记的备忘不随帧数长', () async {
      final base = doc('c', nested: true, sharpen: 40);
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final tiles = await tilesOf(ex, base, 0, layer.tiles);
      final session = await ex.beginLive(
        req(base, 0),
        apply: _into(),
        targets: [for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key)],
      );
      try {
        final stroke = _walk(23, Vec2(cx - 100, cy + 40), points: 160);
        final sizes = <int>[];
        var frames = 0;
        for (var have = 2; have <= stroke.points.length; have += 2) {
          (await session.update(_prefix(stroke, have)))?.dispose();
          frames++;
          if (frames == 10 || frames == 40 || frames == 80) sizes.add(session.debugKeyerRectMemo);
        }
        expect(frames, 80);
        expect(session.debugPatches, greaterThan(40));
        expect(sizes[1], sizes[0], reason: '第 10 帧和第 40 帧之后');
        expect(sizes[2], sizes[0], reason: '第 10 帧和第 80 帧之后');
      } finally {
        session.cancel();
        for (final t in tiles.values) {
          t.image.dispose();
        }
        cache.clear();
      }
    }, timeout: twenty);

    /// 只有基层的会话里把 [stroke] 分 80 帧喂完：第 10、40、80 帧之后按矩形记着的项数，每一帧画了几个 pass
    Future<({List<int> memo, List<int> passes})> eightyFrames(
      EditDocument base,
      LiveStrokeApply apply,
      Stroke stroke,
    ) async {
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final shown = await ex.render(req(base, 0));
      final session = await ex.beginLive(
        req(base, 0),
        apply: apply,
        targets: [LiveTarget(layer.bounds, image: shown.image)],
      );
      final memo = <int>[], passes = <int>[];
      try {
        await session.prepareAhead();
        for (var frame = 1; frame <= 80; frame++) {
          final before = debugPassCount;
          (await session.update(_prefix(stroke, 2 * frame)))?.dispose();
          passes.add(debugPassCount - before);
          if (frame == 10 || frame == 40 || frame == 80) memo.add(session.debugKeyerRectMemo);
        }
        expect(session.debugPatches, greaterThan(40));
      } finally {
        session.cancel();
        shown.dispose();
        cache.clear();
      }
      return (memo: memo, passes: passes);
    }

    for (final (name, apply) in [('参数画笔', _into(param, paramComp)), ('仿制', _clone(const Vec2(150, 90)))]) {
      test('大笔画$name，补丁宽过两格：备忘不随帧数长，别的恢复历史画面每帧只多裁快照的那一个 pass', () async {
        DocRenderExecutor.debugHistoryCropCell = 64;
        final base = doc('c');
        final other = base.updateLocal(_local, (l) => localOf(l.id.value, l.components, const {'saturation': 40}));
        // 一直在恢复历史画面的蒙版上来回画
        final stroke = _walk(
          31,
          Vec2(cx - 110, cy - 30),
          points: 160,
          radius: 70,
          within: ui.Rect.fromLTRB(cx - 170, cy - 80, cx - 40, cy + 30),
        );
        final h = await eightyFrames(base, apply, stroke);
        expect(h.memo, everyElement(h.memo.first), reason: '第 10、40、80 帧之后');
        final q = await eightyFrames(other, apply, stroke);
        expect(q.memo, everyElement(q.memo.first));
        expect([for (var i = 1; i < 80; i++) h.passes[i] - q.passes[i]], everyElement(1));
      }, timeout: twenty);
    }

    test('快照的调色用了 LUT 文件，当前文档没有：晋升的键对得上', () async {
      final lut = await TestLut.create();
      final hook = noSubGraph();
      await scenario(
        '带 LUT 的快照',
        base: doc('a').withSnapshot(hist, withLut(lut)),
        stroke: _walk(17, Vec2(cx + 40, cy - 30)),
        lod: 0,
        executor: hook.executor,
        onFrame: hook.onFrame,
      );
      expect(lut.loaded, isTrue, reason: '没有装上这个 LUT');
    }, timeout: twenty);

    test('会话开出来之后、快照的画面还没算的时候，快照用的 LUT 文件换了内容：这一笔不晋升，之后的渲染 ≡ 冷渲染', () async {
      final lut = await TestLut.create();
      final base = doc('a').withSnapshot(hist, withLut(lut));
      final cache = newCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0);
      final rects = [for (final id in layer.tiles) layer.rectOf(id)];
      final stroke = _walk(42, Vec2(cx + 40, cy - 30), points: 40);
      for (final change in [false, true]) {
        final tiles = await tilesOf(ex, base, 0, layer.tiles);
        cache.clear();
        final session = await ex.beginLive(req(base, 0), apply: _into(), targets: [
          for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: tiles[id]!.image, key: tiles[id]!.key),
        ]);
        try {
          expect(lut.loaded, isTrue);
          final computed = ex.debugSnapshotRects;
          if (change) lut.replace((0.3, 1.0, 0.5));
          for (var have = 5; have <= stroke.points.length; have += 5) {
            (await session.update(_prefix(stroke, have)))?.dispose();
          }
          expect(ex.debugSnapshotRects, greaterThan(computed), reason: '前提：快照的画面是会话开着的时候算的');
          final fin = _committed(stroke);
          final committed = _into()(base, fin);
          final promo = await session.commit(fin);
          await promo.coverageStored;
          expect(promo.promoted, !change);
          expect(promo.finals.isEmpty, change);
          promo.dispose();
          final after = await tilesOf(ex, committed, 0, layer.tiles);
          final got = <TileRect, Uint8List>{};
          for (final id in layer.tiles) {
            got[layer.rectOf(id)] = await _pixels(after[id]!.image);
            after[id]!.image.dispose();
          }
          expectSame(got, await cold(committed, 0, rects), change ? '换了内容' : '没有换');
        } finally {
          session.cancel();
          for (final t in tiles.values) {
            t.image.dispose();
          }
          cache.clear();
        }
      }
      expect(DocRenderExecutor.debugLiveSessions, 0);
    }, timeout: twenty);
  });

  test('透视文档的 PerspectiveParams 在样例里（核对用到的几何确实不是恒等）', () {
    expect(docs['perspective']!.geometry.perspective, isNot(PerspectiveParams.identity));
    expect(docs['crop']!.chain.resamples, isTrue);
    expect(docs['lens']!.chain.resamples, isTrue);
  });
}
