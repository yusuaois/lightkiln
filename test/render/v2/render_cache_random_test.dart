// 渲染缓存的随机测试（阶段 6 子步骤 g）：对一份文档做随机的编辑序列，每一步都断言
// **带缓存的渲染 ≡ 不带缓存的冷渲染（逐位）**。键算错一处就是「显示旧的内容」，最难靠看发现，所以用这个兜。
//
// 每一步随机做一件事：
//   调色（曝光 / 对比 / 高光 / 阴影 / 白 / 黑 / 饱和 / 自然饱和 / 色温 / 色调 / HSL / 曲线 / 颗粒）、降噪、锐化；
//   局部画笔：画一笔、擦掉一笔、改最后一笔；局部调整：新建（画笔 / 线性 / 径向 / 明亮度范围 / 栅格）、删除、
//   改数量 / 反相 / 参数 / 开关、改组件的运算 / 不透明度 / 开关、拖渐变的手柄；
//   修饰：加仿制 / 修复 / 污点修复（含还没有源点的）/ 历史画笔、删一笔、改偏移、层的不透明度和开关、存快照；
//   几何：裁剪、拉直、旋转 90°、翻转、透视、镜头（畸变 / 色差 / 暗角）；
//   撤销 / 重做（回到历史里的任何一份文档）；缩放（换 LOD）、平移（换可见的 tile）。
// 然后用同一个带缓存的执行器（缓存跨步骤留着）渲染当前可见的 tile，隔几步再渲染一次整图预览、一次蒙版显示
// （它们与 tile 共用同一个缓存），与新的、不带缓存的执行器逐位比较。
//
// 种子固定（失败时报种子、第几步、做了什么，能原样重放）。有的种子把缓存的预算设得很小（不断淘汰），
// 有的模拟 Android 的内存下限（缓存不让变大 / 被清空）。
// 步数：RANDOM_STEPS（默认 90）× 4 个种子；主机、Windows GPU、手机（设备套件的 cache 组）都跑。
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/grain_params.dart';
import 'package:e4pix/core/models/hsl_bands.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/core/models/rgb_curves.dart';
import 'package:e4pix/core/models/tone_curve.dart';
import 'package:e4pix/core/registry/retouch_tools.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int _w = 480, _h = 320;
const int _steps = int.fromEnvironment('RANDOM_STEPS', defaultValue: 90);

Future<Uint8List> _pixels(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// 一次随机编辑会话的状态
class _Session {
  final math.Random rnd;
  EditDocument doc;

  /// 撤销历史：做过的每一份文档；[at] 是当前的位置
  final history = <EditDocument>[];
  int at = 0;
  int lod = 0;

  /// 可见的 tile 是从 (vx, vy) 开始的 3×2 块（裁到层内）
  int vx = 0, vy = 0;
  int _id = 0;
  final log = <String>[];

  _Session(int seed, this.doc) : rnd = math.Random(seed) {
    history.add(doc);
  }

  String id(String p) => '${p}_${_id++}';
  double r(double a, double b) => a + (b - a) * rnd.nextDouble();
  T pick<T>(List<T> l) => l[rnd.nextInt(l.length)];
  Vec2 point() => Vec2(r(10, _w - 10), r(10, _h - 10));

  void commit(String what, EditDocument next) {
    log.add(what);
    if (identical(next, doc)) return;
    doc = next;
    history
      ..removeRange(at + 1, history.length)
      ..add(next);
    at = history.length - 1;
  }

  Stroke stroke({double maxRadius = 28}) {
    var p = point();
    final pts = <Vec2>[p];
    for (var i = 0, n = rnd.nextInt(12); i < n; i++) {
      p = Vec2((p.x + r(-25, 25)).clamp(0, _w.toDouble()), (p.y + r(-25, 25)).clamp(0, _h.toDouble()));
      pts.add(p);
    }
    return strokeOf(
      id('s'),
      pts,
      radius: r(3, maxRadius),
      hardness: rnd.nextDouble(),
      flow: rnd.nextBool() ? 1 : r(0.2, 0.9),
      opacity: rnd.nextInt(4) == 0 ? r(0.3, 0.9) : 1,
      mode: rnd.nextInt(5) == 0 ? StrokeMode.erase : StrokeMode.paint,
    );
  }

  List<LocalAdjustment> get editableLocals => [for (final l in doc.locals) if (!l.isPlaceholder) l];

  // ── 各类编辑 ──

  void develop() {
    final d = doc.develop;
    final next = switch (rnd.nextInt(14)) {
      0 => d.copyWith(exposure: r(-1.5, 1.5)),
      1 => d.copyWith(contrast: r(-50, 50)),
      2 => d.copyWith(highlights: r(-80, 80)),
      3 => d.copyWith(shadows: r(-80, 80)),
      4 => d.copyWith(whites: r(-50, 50)),
      5 => d.copyWith(blacks: r(-50, 50)),
      6 => d.copyWith(saturation: r(-40, 40)),
      7 => d.copyWith(vibrance: r(-40, 40)),
      8 => d.copyWith(temperature: 3500 + rnd.nextInt(5000)),
      9 => d.copyWith(tint: r(-30, 30)),
      10 => d.copyWith(
        hsl: HslBands(
          hues: [for (var i = 0; i < 8; i++) i == rnd.nextInt(8) ? r(-20, 20) : 0],
          sats: [for (var i = 0; i < 8; i++) i == rnd.nextInt(8) ? r(-30, 30) : 0],
          lums: [for (var i = 0; i < 8; i++) i == rnd.nextInt(8) ? r(-20, 20) : 0],
        ),
      ),
      11 => d.copyWith(
        curves: rnd.nextBool()
            ? RgbCurves.identity
            : RgbCurves(master: ToneCurve([const Offset2(0, 0), Offset2(0.4, r(0.25, 0.55)), const Offset2(1, 1)])),
      ),
      12 => d.copyWith(grain: GrainParams(amount: rnd.nextBool() ? 0 : r(10, 60), size: r(1, 2.5))),
      _ => d.copyWith(exposure: d.exposure + 0.05),
    };
    commit('调色', doc.copyWith(develop: next));
  }

  void detail() {
    final d = doc.develop;
    final next = switch (rnd.nextInt(6)) {
      0 => d.copyWith(denoiseLuma: rnd.nextBool() ? 0 : r(5, 80)),
      1 => d.copyWith(denoiseColor: rnd.nextBool() ? 0 : r(5, 80)),
      2 => d.copyWith(sharpenAmount: rnd.nextBool() ? 0 : r(10, 100)),
      3 => d.copyWith(sharpenRadius: r(0.5, 3)),
      4 => d.copyWith(sharpenMasking: r(0, 80)),
      _ => d.copyWith(denoiseLuma: 0, denoiseColor: 0, sharpenAmount: 0),
    };
    commit('降噪 / 锐化', doc.copyWith(develop: next));
  }

  void brush() {
    final withBrush = [
      for (final l in editableLocals)
        if (l.components.any((c) => c is BrushComponent)) l,
    ];
    if (withBrush.isEmpty) return newLocal(kind: 0);
    final l = pick(withBrush);
    final c = pick(l.components.whereType<BrushComponent>().toList());
    final strokes = [...c.strokes];
    final what = rnd.nextInt(6);
    if (what <= 2 || strokes.isEmpty) {
      strokes.add(stroke());
    } else if (what == 3) {
      strokes.removeAt(rnd.nextInt(strokes.length));
    } else if (what == 4) {
      strokes.removeLast();
    } else {
      final i = rnd.nextInt(strokes.length);
      strokes[i] = strokes[i].copyWith(radius: r(3, 30), opacity: r(0.4, 1));
    }
    commit(
      '画笔 $what',
      doc.updateLocal(l.id, (l) => l.updateComponent(c.id, (c) => (c as BrushComponent).copyWith(strokes: strokes))),
    );
  }

  MaskComponent component(int kind) => switch (kind % 5) {
    0 => BrushComponent(id: NodeId(id('c')), op: pick(MaskOp.values), strokes: [stroke(), if (rnd.nextBool()) stroke()]),
    1 => LinearGradientComponent(id: NodeId(id('c')), op: pick(MaskOp.values), start: point(), end: point()),
    2 => RadialGradientComponent(
      id: NodeId(id('c')),
      op: pick(MaskOp.values),
      center: point(),
      rx: r(20, 150),
      ry: r(20, 150),
      rotation: r(0, 3),
      feather: r(0.1, 0.9),
      inverted: rnd.nextBool(),
    ),
    3 => LuminanceRangeComponent(
      id: NodeId(id('c')),
      op: pick(MaskOp.values),
      curve: rnd.nextBool()
          ? LumPresetCurve(pick(LumPreset.values))
          : LumCustomCurve(lo: r(0, 0.4), hi: r(0.5, 1), feather: r(0.02, 0.2)),
    ),
    _ => halfRaster(id('c'), doc.source),
  };

  void newLocal({int? kind}) {
    final comps = [component(kind ?? rnd.nextInt(5)), if (rnd.nextInt(3) == 0) component(rnd.nextInt(5))];
    commit(
      '新建局部调整',
      doc.addLocal(
        localOf(
          id('l'),
          comps,
          {pick(['exposure', 'saturation', 'contrast', 'shadows', 'temperatureShift']): r(-0.8, 0.8) * (rnd.nextBool() ? 1 : 40)},
          amount: r(0.4, 1),
          invert: rnd.nextInt(5) == 0,
        ),
      ),
    );
  }

  void local() {
    final ls = editableLocals;
    if (ls.isEmpty || rnd.nextInt(7) == 0) return newLocal();
    final l = pick(ls);
    switch (rnd.nextInt(9)) {
      case 0:
        if (ls.length > 1) return commit('删除局部调整', doc.removeLocal(l.id));
        return commit('改数量', doc.updateLocal(l.id, (l) => l.copyWith(amount: r(0.1, 1))));
      case 1:
        return commit('改数量', doc.updateLocal(l.id, (l) => l.copyWith(amount: r(0, 1))));
      case 2:
        return commit('反相', doc.updateLocal(l.id, (l) => l.copyWith(invert: !l.invert)));
      case 3:
        return commit('开关', doc.updateLocal(l.id, (l) => l.copyWith(enabled: !l.enabled)));
      case 4:
        if (l.effect is! ParamsEffect) return;
        return commit('改局部参数', doc.updateLocal(l.id, (l) => l.withParam(pick(['exposure', 'highlights', 'whites']), r(-1, 1))));
      case 5:
        return commit('加组件', doc.updateLocal(l.id, (l) => l.addComponent(component(rnd.nextInt(5)))));
      case 6:
        if (l.components.length < 2) return;
        return commit('删组件', doc.updateLocal(l.id, (l) => l.removeComponent(pick(l.components).id)));
      case 7:
        final c = pick(l.components);
        return commit(
          '组件的运算 / 不透明度 / 开关',
          doc.updateLocal(
            l.id,
            (l) => l.updateComponent(
              c.id,
              (c) => switch (rnd.nextInt(3)) {
                0 => c.withHeader(op: pick(MaskOp.values)),
                1 => c.withHeader(opacity: r(0, 1)),
                _ => c.withHeader(enabled: !c.enabled),
              },
            ),
          ),
        );
      default:
        // 拖渐变的手柄
        final grads = l.components.where((c) => c is LinearGradientComponent || c is RadialGradientComponent).toList();
        if (grads.isEmpty) return;
        final g = pick(grads);
        return commit(
          '拖手柄',
          doc.updateLocal(
            l.id,
            (l) => l.updateComponent(
              g.id,
              (c) => switch (c) {
                LinearGradientComponent() => c.copyWith(end: point()),
                RadialGradientComponent() => c.copyWith(center: point(), rx: r(20, 150)),
                _ => c,
              },
            ),
          ),
        );
    }
  }

  void retouch() {
    final strokes = doc.retouchStrokes.toList();
    final snapshots = [for (final e in doc.snapshots.entries) if (e.value is HistorySnapshot) e.key];
    switch (rnd.nextInt(9)) {
      case 0 || 1 || 2:
        final tool = pick(['clone', 'clone', 'heal', 'spotHeal', 'spotPending', if (snapshots.isNotEmpty) 'history']);
        final s = stroke(maxRadius: 16);
        final ToolData data = switch (tool) {
          'clone' || 'heal' => OffsetToolData(Vec2(r(-120, 120), r(-80, 80))),
          'spotHeal' => SpotHealData(offset: Vec2(r(-60, 60), r(-40, 40))),
          'spotPending' => SpotHealData.pending,
          _ => HistoryToolData(snapshotId: pick(snapshots)),
        };
        return commit(
          '加修饰（$tool）',
          doc.appendRetouchStroke(
            RetouchStroke(
              stroke: tool.startsWith('spot') ? s.copyWith(points: StrokePoints.fromVecs([point()])) : s,
              toolId: tool == 'spotPending' ? 'spotHeal' : tool,
              toolVersion: 1,
              data: data,
            ),
            newLayerId: NodeId(id('r')),
          ),
        );
      case 3:
        if (strokes.isEmpty) return;
        final victim = pick(strokes);
        return commit('删一笔修饰', doc.removeRetouchStrokesWhere((s) => identical(s, victim)));
      case 4:
        final movable = [for (final s in strokes) if (s.data is OffsetToolData) s];
        if (movable.isEmpty) return;
        final s = pick(movable);
        return commit(
          '改偏移',
          doc.replaceRetouchStroke(
            s.stroke.id,
            RetouchStroke(
              stroke: s.stroke,
              toolId: s.toolId,
              toolVersion: s.toolVersion,
              data: OffsetToolData(Vec2(r(-120, 120), r(-80, 80))),
            ),
          ),
        );
      case 5 || 6:
        final layers = [for (final l in doc.retouch.layers) if (!l.isPlaceholder) l];
        if (layers.isEmpty) return;
        final l = pick(layers);
        final next = rnd.nextBool() ? l.copyWith(opacity: pick([1.0, 0.6, 0.35])) : l.copyWith(enabled: !l.enabled);
        return commit(
          '修饰层的不透明度 / 开关',
          doc.copyWith(
            retouch: RetouchStack(
              layers: [for (final x in doc.retouch.layers) identical(x, l) ? next : x],
              extras: doc.retouch.extras,
            ),
          ),
        );
      case 7:
        // 新开一层：之后的修饰笔画进新的层
        return commit(
          '新的修饰层',
          doc.copyWith(
            retouch: RetouchStack(
              layers: [
                ...doc.retouch.layers,
                RetouchLayer(
                  id: NodeId(id('r')),
                  strokes: [
                    RetouchStroke(
                      stroke: stroke(maxRadius: 14),
                      toolId: 'clone',
                      toolVersion: 1,
                      data: OffsetToolData(Vec2(r(-100, 100), r(-60, 60))),
                    ),
                  ],
                ),
              ],
              extras: doc.retouch.extras,
            ),
          ),
        );
      default:
        // 存快照（之后的历史画笔可以引用它）
        return commit(
          '存快照',
          doc.withSnapshot(
            NodeId(id('h')),
            HistorySnapshot(
              label: 'snap',
              at: DateTime.utc(2026, 11, 1).add(Duration(minutes: _id)),
              fromRevision: at,
              develop: doc.develop,
              retouch: doc.retouch,
            ),
          ),
        );
    }
  }

  void geometry() {
    final g = doc.geometry;
    final o = g.orient;
    OrientGeometry orient({int? turns, double? straighten, bool? flipH, bool? flipV}) => OrientGeometry(
      quarterTurns: turns ?? o.quarterTurns,
      straighten: straighten ?? o.straighten,
      flipH: flipH ?? o.flipH,
      flipV: flipV ?? o.flipV,
    );
    final next = switch (rnd.nextInt(10)) {
      0 => g.copyWith(crop: CropBox(x: r(0, 0.2), y: r(0, 0.2), width: r(0.6, 0.8), height: r(0.6, 0.8))),
      1 => g.copyWith(crop: CropBox.full),
      2 => g.copyWith(orient: orient(straighten: rnd.nextBool() ? 0 : r(-8, 8))),
      3 => g.copyWith(orient: orient(turns: (o.quarterTurns + 1) % 4)),
      4 => g.copyWith(orient: orient(flipH: !o.flipH)),
      5 => g.copyWith(orient: orient(flipV: !o.flipV)),
      6 => g.copyWith(
        perspective: rnd.nextBool()
            ? PerspectiveParams.identity
            : PerspectiveParams(topLeftX: r(0, 0.08), topRightX: r(-0.08, 0), bottomLeftY: r(-0.03, 0.03)),
      ),
      7 => g.copyWith(
        lens: g.lens.copyWith(distortionEnabled: !g.lens.distortionEnabled, distortionK1: r(-0.1, 0.1)),
      ),
      8 => g.copyWith(
        lens: g.lens.copyWith(enabled: !g.lens.enabled, caRed: r(0.999, 1.001), caBlue: r(0.999, 1.001)),
      ),
      _ => g.copyWith(
        lens: g.lens.copyWith(vignettingEnabled: !g.lens.vignettingEnabled, vignettingK1: r(-0.4, 0.4)),
      ),
    };
    commit('几何', doc.copyWith(geometry: next));
  }

  void undoRedo() {
    if (history.length < 2) return;
    // 多数时候一步，偶尔跳到任意一份
    final to = switch (rnd.nextInt(4)) {
      0 => rnd.nextInt(history.length),
      1 => math.min(history.length - 1, at + 1),
      _ => math.max(0, at - 1 - rnd.nextInt(2)),
    };
    log.add('撤销 / 重做 → $to');
    at = to;
    doc = history[at];
  }

  void view() {
    if (rnd.nextBool()) {
      lod = rnd.nextInt(3);
      log.add('缩放 → LOD $lod');
    } else {
      vx += rnd.nextInt(3) - 1;
      vy += rnd.nextInt(3) - 1;
      log.add('平移');
    }
  }

  void step() {
    final n = rnd.nextInt(100);
    if (n < 16) {
      develop();
    } else if (n < 22) {
      detail();
    } else if (n < 44) {
      brush();
    } else if (n < 58) {
      local();
    } else if (n < 72) {
      retouch();
    } else if (n < 80) {
      geometry();
    } else if (n < 90) {
      undoRedo();
    } else {
      view();
    }
  }

  /// 当前可见的 tile：层里从 (vx, vy) 开始的 3×2 块
  List<TileId> visible() {
    final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, lod);
    final all = layer.tiles;
    if (all.length <= 6) return all;
    final nx = all.map((t) => t.ix).reduce(math.max) + 1, ny = all.map((t) => t.iy).reduce(math.max) + 1;
    vx = vx.clamp(0, math.max(0, nx - 3));
    vy = vy.clamp(0, math.max(0, ny - 2));
    return [
      for (final t in all)
        if (t.ix >= vx && t.ix < vx + 3 && t.iy >= vy && t.iy < vy + 2) t,
    ];
  }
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

  EditDocument start() {
    final d = sampleDocs(_w, _h)['locals']!;
    return d.copyWith(
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_main'),
            strokes: [
              RetouchStroke(
                stroke: strokeOf('s_c0', [const Vec2(120, 90), const Vec2(150, 110)], radius: 12),
                toolId: 'clone',
                toolVersion: 1,
                data: const OffsetToolData(Vec2(90, 40)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// [make]：这个种子用的缓存；[memory]：每一步之后系统的「可用内存」（模拟 Android 的硬下限）
  Future<void> session(int seed, {required TileCache Function(_Session s, int? Function() avail) make}) async {
    final s = _Session(seed, start());
    int? avail;
    final cache = make(s, () => avail);
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache);
    final plain = DocRenderExecutor(shaders);
    var tilesCompared = 0, wholes = 0, masks = 0;

    String where(int i) => '种子 $seed，第 $i 步（${s.log.isEmpty ? '开始' : s.log.last}）\n最近的操作：${s.log.skip(math.max(0, s.log.length - 12)).join(' → ')}';

    Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor e, List<TileId> ids, {bool transient = false}) async {
      final images = <TileId, ui.Image>{};
      await e.renderTiles(
        DocRenderRequest(
          document: s.doc,
          purpose: DocPurpose.viewport,
          source: source,
          outputLod: s.lod,
          transient: transient,
        ),
        ids,
        (id, img) => images[id] = img,
      );
      final out = <TileId, Uint8List>{};
      for (final en in images.entries) {
        out[en.key] = await _pixels(en.value);
        en.value.dispose();
      }
      return out;
    }

    Future<void> whole(int i, DocPurpose purpose, {NodeId? mask, int lod = 1}) async {
      final r = DocRenderRequest(document: s.doc, purpose: purpose, source: source, outputLod: lod, maskLocal: mask);
      final a = await ex.render(r);
      final b = await plain.render(r);
      try {
        expect(listEquals(await _pixels(a.image), await _pixels(b.image)), isTrue, reason: '${purpose.name} 整图：${where(i)}');
      } finally {
        a.dispose();
        b.dispose();
      }
    }

    for (var i = 0; i <= _steps; i++) {
      if (i > 0) s.step();
      // 模拟内存：偶尔掉到「不让变大」「清空」以下，再恢复
      avail = switch (s.rnd.nextInt(12)) {
        0 => 1800 << 20,
        1 => 1200 << 20,
        _ => 6000 << 20,
      };
      cache.debugForgetMemoryReading();

      final ids = s.visible();
      // 拖动途中的渲染（transient）与正式的渲染像素可以不同（带降噪时前者在这一层上直接降噪，后者从全尺寸的
      // 结果缩小而来）：冷渲染要用同一个请求
      final dragging = s.rnd.nextInt(5) == 0;
      final a = await tiles(ex, ids, transient: dragging);
      final b = await tiles(plain, ids, transient: dragging);
      expect(a.keys.toSet(), ids.toSet(), reason: where(i));
      for (final id in ids) {
        tilesCompared++;
        if (!listEquals(a[id], b[id])) {
          fail('tile $id（LOD ${s.lod}）带缓存的渲染与冷渲染不同：${where(i)}');
        }
      }
      if (i % 4 == 0) {
        wholes++;
        await whole(i, DocPurpose.viewport, lod: 1 + s.rnd.nextInt(2));
      }
      if (i % 5 == 0) {
        // 蒙版显示：图里有蒙版的局部调整（刚新建、还没生效的也能看）
        final shown = [
          for (final l in s.editableLocals)
            if (DocGraphBuilder.build(s.doc, maskLocal: l.id).maskEnd.containsKey(l.id)) l.id,
        ];
        if (shown.isNotEmpty) {
          masks++;
          await whole(i, DocPurpose.maskView, mask: s.pick(shown));
        }
      }
    }
    // ignore: avoid_print
    print(
      '种子 $seed：$_steps 步，比了 $tilesCompared 个 tile、$wholes 次整图、$masks 次蒙版显示；'
      '缓存 ${cache.length} 项 ${(cache.bytes / (1 << 20)).toStringAsFixed(1)} MB，'
      '命中 ${cache.hits}，淘汰 ${cache.evictions}，内存下限拒绝 ${cache.refusedByMemory} / 清空 ${cache.clearedByMemory}',
    );
  }

  for (final seed in [1, 2, 3, 4]) {
    test('随机编辑序列（种子 $seed）：带缓存的渲染 ≡ 冷渲染', () async {
      await session(
        seed,
        make: (s, avail) => switch (seed % 4) {
          // 预算很小：一次渲染里不断淘汰
          2 => TileCache(budgetBytes: 600 << 10, availableMemory: () => null),
          // Android 的内存下限：可用内存忽高忽低
          3 => TileCache(
            budgetBytes: 64 << 20,
            stopBelowBytes: TileCache.androidStopBelowBytes,
            clearBelowBytes: TileCache.androidClearBelowBytes,
            availableMemory: avail,
          ),
          _ => TileCache(availableMemory: () => null),
        },
      );
    }, timeout: const Timeout(Duration(minutes: 30)));
  }
}
