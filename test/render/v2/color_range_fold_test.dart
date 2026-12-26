// 颜色范围组件的渲染（`lib/core/color/color_distance.dart`，shader 里「颜色的距离」那一段）。设备上也跑
// （设备套件的 mask 组）：
//   flutter run test/device/render_v2_device_suite.dart -d <android 设备> --dart-define=SUITE=mask
//
// ① 蒙版 ≡ Dart 里用 double 按定义算的：两种距离，1–4 个颜色，「范围」从 0 到 1；
// ② 几个组件叠在一起（加、减、交，不透明度，数量，反相）≡ 按定义折叠；
// ③ 效果里用的覆盖率与蒙版显示一致；tile ≡ 整图；调过色的照片上比的是调色之后的颜色，恢复历史画面的局部调整、
//    组件多到要分两组折叠时也一样；
// ④ 还没有取颜色的颜色范围当成没有这个组件；
// ⑤ 缓存：改范围、加颜色，画笔不重画、不重新 warp；结果 ≡ 冷渲染。
//
// 对参照的口径：shader 用 float32 算距离，和 double 算的差一点，过渡很陡时这一点就是零点几级。所以不比「差几级」，
// 看渲染出来的数是不是落在距离加减 [_dEps] 对应的两个值之间，两头再各让出 [_levelSlack] 级。
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/color/color_distance.dart';
import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/graph/v2/mask_fold.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 480, kH = 320;

/// float32 算的距离和 double 算的最多差多少
const double _dEps = 2e-6;

/// 四舍五入的半级，加上 GPU 把浮点转成 8 位时允许的误差
const double _levelSlack = 0.5 + 0.13;

/// 色卡上的八个颜色（0–255），取颜色就取它们：绿、天蓝、肤色、暗红、灰、近黑、近白、黄
const _anchors = [
  (77, 140, 64),
  (89, 140, 217),
  (217, 158, 133),
  (64, 13, 15),
  (128, 128, 128),
  (3, 3, 2),
  (250, 250, 245),
  (230, 200, 40),
];

/// 在色卡的第 [i] 个颜色上取到的：编码值取四位小数
List<double> _sample(int i) {
  final (r, g, b) = _anchors[i];
  return [for (final v in [r, g, b]) (v / 255 * 1e4).round() / 1e4];
}

/// 色卡：最上面一条灰阶；中间八块，每块中心是 [_anchors] 的一个颜色，横着走越来越亮、竖着走颜色越来越偏；
/// 再往下一条色相环；最下面是随机颜色
Uint8List _chart(int w, int h) {
  final rnd = math.Random(29);
  final px = Uint8List(w * h * 4);
  final top = h ~/ 8, bw = w ~/ 4, bh = h ~/ 4, hueTop = top + 2 * bh, hueH = h ~/ 6;
  int level(double v) => v.round().clamp(0, 255);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final List<int> c;
      if (y < top) {
        final gray = x * 256 ~/ w;
        c = [gray, gray, gray];
      } else if (y < hueTop) {
        final row = (y - top) ~/ bh, col = math.min(x ~/ bw, 3);
        final (r, g, b) = _anchors[row * 4 + col];
        final gain = 1 + 0.5 * (x - col * bw - bw / 2) / (bw / 2);
        final shift = 40 * (y - top - row * bh - bh / 2) / (bh / 2);
        c = [level(r * gain + shift), level(g * gain - shift / 2), level(b * gain - shift / 2)];
      } else if (y < hueTop + hueH) {
        final hue = 6.0 * x / w, value = 0.35 + 0.65 * (y - hueTop) / hueH;
        double channel(double shift) {
          final k = (shift + hue) % 6;
          return value * (1 - 0.8 * math.max(0, math.min(math.min(k, 4 - k), 1)));
        }

        c = [level(255 * channel(5)), level(255 * channel(3)), level(255 * channel(1))];
      } else {
        c = [rnd.nextInt(256), rnd.nextInt(256), rnd.nextInt(256)];
      }
      px.setRange((y * w + x) * 4, (y * w + x) * 4 + 4, [...c, 255]);
    }
  }
  return px;
}

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

Future<ui.Image> _imageOf(Uint8List rgba, int w, int h) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

/// 一个组件在一个像素上的 x 落在哪两个数之间
typedef _Span = ({double lo, double hi});

const _Span _one = (lo: 1, hi: 1);

/// 蒙版折叠的定义（mask_compose.frag 文件头），两头分开折：加、交对 x 是增的，减是减的，三种对 c 都是增的
_Span _fold(List<(MaskOp, double, _Span)> items, double amount, bool invert) {
  var lo = 0.0, hi = 0.0;
  for (final (op, o, x) in items) {
    final xl = x.lo * o, xh = x.hi * o;
    switch (op) {
      case MaskOp.add:
        lo = lo + (1 - lo) * xl;
        hi = hi + (1 - hi) * xh;
      case MaskOp.subtract:
        lo = lo * (1 - xh);
        hi = hi * (1 - xl);
      case MaskOp.intersect:
        lo = lo * (1 - o + xl);
        hi = hi * (1 - o + xh);
    }
  }
  if (invert) (lo, hi) = (1 - hi, 1 - lo);
  return (lo: lo * amount, hi: hi * amount);
}

void main() {
  late ShaderRegistry shaders;
  late Uint8List chartPx;
  late ui.Image chartImage;
  late CanonicalSource chart;
  final info = sourceOf(kW, kH);
  // 没有调色、没有几何，LOD 0：调色之后的图就是源图
  const plain = DevelopParams();

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    chartPx = _chart(kW, kH);
    chartImage = await _imageOf(chartPx, kW, kH);
    chart = CanonicalSource(chartImage, info);
  });
  tearDownAll(() => chartImage.dispose());
  tearDown(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
  });

  EditDocument docOf(List<LocalAdjustment> locals, {DevelopParams develop = plain}) =>
      EditDocument(source: info, develop: develop, locals: locals);

  DocRenderRequest request(EditDocument doc, {NodeId? mask, DocPurpose? purpose}) => DocRenderRequest(
    document: doc,
    purpose: purpose ?? (mask == null ? DocPurpose.viewport : DocPurpose.maskView),
    maskLocal: mask,
    source: chart,
    outputLod: 0,
  );

  Future<Uint8List> render(EditDocument doc, {NodeId? mask, DocPurpose? purpose}) async {
    final r = await DocRenderExecutor(shaders).render(request(doc, mask: mask, purpose: purpose));
    try {
      return await _bytes(r.image);
    } finally {
      r.dispose();
    }
  }

  Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor ex, EditDocument doc, {NodeId? mask}) async {
    final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
    final images = <TileId, ui.Image>{};
    try {
      await ex.renderTiles(request(doc, mask: mask), layer.tiles, (id, img) => images[id] = img);
      return {for (final e in images.entries) e.key: await _bytes(e.value)};
    } finally {
      for (final img in images.values) {
        img.dispose();
      }
    }
  }

  /// tile 与整层渲染 [whole] 不同的像素数
  int differing(Uint8List whole, TileLayer layer, Map<TileId, Uint8List> t) {
    var n = 0;
    for (final e in t.entries) {
      final r = layer.rectOf(e.key);
      for (var y = 0; y < r.height; y++) {
        for (var x = 0; x < r.width; x++) {
          final a = ((r.top + y) * kW + r.left + x) * 4, b = (y * r.width + x) * 4;
          for (var c = 0; c < 4; c++) {
            if (whole[a + c] != e.value[b + c]) {
              n++;
              break;
            }
          }
        }
      }
    }
    return n;
  }

  ColorRangeComponent color(
    String id,
    List<int> picks, {
    double range = 0.5,
    ColorMetric metric = ColorMetric.ycc,
    MaskOp op = MaskOp.add,
    double opacity = 1,
  }) => ColorRangeComponent(
    id: NodeId(id),
    op: op,
    opacity: opacity,
    samples: [for (final i in picks) _sample(i)],
    range: range,
    metric: metric,
  );

  /// 处处是 1 的渐变（整张图都在终点之后）
  const everywhere = LinearGradientComponent(
    id: NodeId('c_all'),
    op: MaskOp.add,
    start: Vec2(0, -2000),
    end: Vec2(0, -1000),
  );
  BrushComponent brush(String id, List<Vec2> pts, {double radius = 70}) => BrushComponent(
    id: NodeId(id),
    op: MaskOp.add,
    strokes: [strokeOf('s_$id', pts, radius: radius, hardness: 0.4)],
  );

  /// 画面 [on]（不给就是色卡）的像素 [i] 到 [c] 里最近的颜色有多远
  double distanceAt(ColorRangeComponent c, int i, [Uint8List? on]) {
    final px = on ?? chartPx;
    final p = colorFeature(c.metric, px[i * 4] / 255, px[i * 4 + 1] / 255, px[i * 4 + 2] / 255);
    var d = double.infinity;
    for (final s in c.samples) {
      d = math.min(d, colorDistance(c.metric, p, colorFeature(c.metric, s[0], s[1], s[2])));
    }
    return d;
  }

  _Span spanAt(ColorRangeComponent c, int i, [Uint8List? on]) {
    final band = colorRangeBand(c.metric, c.range);
    final d = distanceAt(c, i, on);
    return (lo: colorRangeSelect(d + _dEps, band), hi: colorRangeSelect(d - _dEps, band));
  }

  /// 蒙版显示 [shown] 对每个像素该落在的区间 [want]；回统计（最远离区间多少级、选满 / 没选上 / 过渡的像素数）
  Map<String, Object> compare(String name, Uint8List shown, _Span Function(int i) want, double Function(int i) exact) {
    var outside = 0.0, farthest = 0.0, full = 0, none = 0, between = 0;
    String? first;
    for (var i = 0; i < kW * kH; i++) {
      final got = shown[i * 4 + 3];
      final span = want(i);
      final over = math.max(255 * span.lo - _levelSlack - got, got - 255 * span.hi - _levelSlack);
      if (over > 0) {
        first ??=
            '(${i % kW}, ${i ~/ kW})：蒙版 $got，该在 ${(255 * span.lo).toStringAsFixed(3)}–${(255 * span.hi).toStringAsFixed(3)} 之间';
      }
      outside = math.max(outside, over);
      farthest = math.max(farthest, (got - 255 * exact(i)).abs());
      if (got == 255) {
        full++;
      } else if (got == 0) {
        none++;
      } else {
        between++;
      }
    }
    final stats = <String, Object>{
      'case': name,
      'farthest': double.parse(farthest.toStringAsFixed(4)),
      'full': full,
      'none': none,
      'between': between,
    };
    // ignore: avoid_print
    print('COLORREF|${jsonEncode(stats)}');
    expect(first, isNull, reason: '$name：$first（最远超出 ${outside.toStringAsFixed(3)} 级）');
    return stats;
  }

  test('没有局部调整时，渲染出来的就是色卡', () async {
    expect(await render(docOf(const [])), chartPx);
  });

  group('① 蒙版 ≡ 按定义算的', () {
    for (final (metric, picks, range) in const [
      (ColorMetric.ycc, [0], 0.0),
      (ColorMetric.ycc, [0], 0.25),
      (ColorMetric.ycc, [0], 0.5),
      (ColorMetric.ycc, [0], 0.75),
      (ColorMetric.ycc, [0], 1.0),
      (ColorMetric.ycc, [1, 2], 0.5),
      (ColorMetric.ycc, [7, 3, 1], 0.3),
      (ColorMetric.ycc, [0, 1, 2, 3], 0.0),
      (ColorMetric.ycc, [0, 1, 2, 3], 0.5),
      (ColorMetric.ycc, [4, 5, 6, 7], 1.0),
      (ColorMetric.ycc, [4], 0.5),
      (ColorMetric.ycc, [5], 0.5),
      (ColorMetric.ycc, [6], 0.5),
      (ColorMetric.srgb, [0], 0.0),
      (ColorMetric.srgb, [2], 0.5),
      (ColorMetric.srgb, [1], 1.0),
      (ColorMetric.srgb, [3, 4, 5, 7], 0.5),
    ]) {
      test('${metric.name}，颜色 $picks，范围 $range', () async {
        final c = color('col', picks, range: range, metric: metric);
        final doc = docOf([localOf('l', [c], {'exposure': 0.9})]);
        final band = colorRangeBand(metric, range);
        final stats = compare(
          '${metric.name}$picks@$range',
          await render(doc, mask: const NodeId('l')),
          (i) => spanAt(c, i),
          (i) => colorRangeSelect(distanceAt(c, i), band),
        );
        // 范围很小时只有和取的颜色差不了几级的像素选得上
        final few = range < 0.3 ? 0 : 300;
        expect(stats['full'] as int, greaterThan(few), reason: '用例里要有选满的像素');
        expect(stats['between'] as int, greaterThan(few), reason: '用例里要有过渡的像素');
        expect(stats['none'] as int, greaterThan(kW * kH ~/ 4), reason: '用例里要有没选上的像素');
      });
    }

    test('取的颜色本身一定选满，范围是 0 时也一样', () async {
      for (final metric in ColorMetric.values) {
        final c = color('col', const [0, 1, 2, 3], range: 0, metric: metric);
        final shown = await render(docOf([localOf('l', [c], {'exposure': 0.9})]), mask: const NodeId('l'));
        for (final pick in const [0, 1, 2, 3]) {
          final (r, g, b) = _anchors[pick];
          var seen = 0;
          for (var i = 0; i < kW * kH; i++) {
            if (chartPx[i * 4] != r || chartPx[i * 4 + 1] != g || chartPx[i * 4 + 2] != b) continue;
            seen++;
            expect(shown[i * 4 + 3], 255, reason: '${metric.name}：颜色 $pick 在 (${i % kW}, ${i ~/ kW})');
          }
          expect(seen, greaterThan(0), reason: '色卡上要有颜色 $pick');
        }
      }
    });
  });

  group('② 几个组件叠在一起 ≡ 按定义折叠', () {
    final stacks = <String, List<MaskComponent>>{
      '整张图 ∩ 颜色': [everywhere, color('a', const [0, 1], op: MaskOp.intersect, opacity: 0.8)],
      '四个颜色范围': [
        color('a', const [0, 1], opacity: 0.8),
        color('b', const [2], range: 0.7),
        color('c', const [4], range: 1, metric: ColorMetric.srgb, op: MaskOp.subtract, opacity: 0.6),
        color('d', const [7, 0], range: 0.6, op: MaskOp.intersect, opacity: 0.7),
      ],
    };
    for (final e in stacks.entries) {
      for (final (amount, invert) in const [(1.0, false), (0.9, true)]) {
        test('${e.key}，数量 $amount${invert ? '，反相' : ''}', () async {
          final doc = docOf([localOf('l', e.value, {'exposure': 0.9}, amount: amount, invert: invert)]);
          _Span at(int i, {required bool exact}) => _fold([
            for (final c in e.value)
              (
                c.op,
                c.opacity,
                switch (c) {
                  ColorRangeComponent() when exact => () {
                    final x = colorRangeSelect(distanceAt(c, i), colorRangeBand(c.metric, c.range));
                    return (lo: x, hi: x);
                  }(),
                  ColorRangeComponent() => spanAt(c, i),
                  _ => _one,
                },
              ),
          ], amount, invert);
          final stats = compare(
            '${e.value.length}comps@$amount${invert ? 'i' : ''}',
            await render(doc, mask: const NodeId('l')),
            (i) => at(i, exact: false),
            (i) => at(i, exact: true).lo,
          );
          expect(stats['between'] as int, greaterThan(kW * kH ~/ 50), reason: '用例里要有过渡的像素');
        });
      }
    }
  });

  group('③ 效果', () {
    final stroke = brush('b', const [Vec2(40, 60), Vec2(240, 160), Vec2(440, 250)], radius: 110);
    final picked = color('col', const [0, 1, 2, 7], range: 0.7, op: MaskOp.intersect);

    test('效果里用的覆盖率与蒙版显示一致', () async {
      final doc = docOf([localOf('l', [stroke, picked], {'exposure': 0.9})]);
      final shown = await render(doc, mask: const NodeId('l'));
      final out = await render(doc);
      final all = await render(docOf([localOf('l_all', [everywhere], {'exposure': 0.9})]));
      var worst = 0.0, n = 0, selected = 0;
      for (var i = 0; i < kW * kH; i++) {
        var best = 0, ch = 0;
        for (var k = 0; k < 3; k++) {
          final d = (all[i * 4 + k] - chartPx[i * 4 + k]).abs();
          if (d > best) {
            best = d;
            ch = k;
          }
        }
        if (best < 40) continue;
        final implied = (out[i * 4 + ch] - chartPx[i * 4 + ch]) / (all[i * 4 + ch] - chartPx[i * 4 + ch]);
        worst = math.max(worst, (implied - shown[i * 4 + 3] / 255).abs());
        n++;
        if (shown[i * 4 + 3] > 128) selected++;
      }
      expect(n, greaterThan(kW * kH ~/ 3));
      expect(selected, greaterThan(kW * kH ~/ 50), reason: '用例里要有选上的像素');
      expect(worst, lessThanOrEqualTo(0.04), reason: '效果里的覆盖率与蒙版显示最多差 $worst');
    });

    // 调过色、前面还有一个改了画面的局部调整：这时调色之后的图既不是原图，也不是这个局部调整的输入
    const develop = DevelopParams(exposure: 0.5, contrast: 20, saturation: 30);
    const l = NodeId('l');
    const snap = NodeId('h_e');
    final before = localOf('l_before', [
      const LinearGradientComponent(id: NodeId('c_before'), start: Vec2(0, -2000), end: Vec2(0, -1000)),
    ], {'exposure': -0.7});
    EditDocument of(List<MaskComponent> comps, {bool restore = false}) => EditDocument(
      source: info,
      develop: develop,
      locals: [
        before,
        restore
            ? LocalAdjustment(id: l, components: comps, effect: const HistoryRestoreEffect(snap))
            : localOf('l', comps, {'exposure': 0.9}),
      ],
      snapshots: {
        snap: HistorySnapshot(
          label: 'e',
          at: DateTime.utc(2026, 1, 2),
          fromRevision: 2,
          develop: const DevelopParams(exposure: -1.5, saturation: -40),
        ),
      },
    );

    /// 调色之后的图，和在它上面取了两个颜色（绿、肤色两块的中心）的颜色范围
    Future<(Uint8List, ColorRangeComponent)> pickOnDeveloped() async {
      // 有没有局部调整生效会改调色那一步的抖动，所以拿带着局部调整的文档渲染
      final developed = await render(of(const [everywhere]), purpose: DocPurpose.developedSample);
      expect(developed, isNot(chartPx));
      List<double> pick(int col, int row) {
        final i = (kH ~/ 8 + row * (kH ~/ 4) + kH ~/ 8) * kW + col * (kW ~/ 4) + kW ~/ 8;
        return [for (var k = 0; k < 3; k++) (developed[i * 4 + k] / 255 * 1e4).round() / 1e4];
      }

      final c = ColorRangeComponent(
        id: const NodeId('col'),
        op: MaskOp.add,
        samples: [pick(0, 0), pick(2, 0)],
        range: 0.6,
      );
      return (developed, c);
    }

    /// 效果 [out] 用的是蒙版显示 [shown] 的那张蒙版：选满的地方和整张图都选上时（[all]）一样，没选上的地方和没有
    /// 这个局部调整时（[base]）一样
    void expectFollows(Uint8List out, Uint8List shown, Uint8List all, Uint8List base) {
      var asAll = 0, asBase = 0;
      for (var i = 0; i < kW * kH; i++) {
        final same = shown[i * 4 + 3] == 255 ? all : (shown[i * 4 + 3] == 0 ? base : null);
        if (same == null) continue;
        for (var k = 0; k < 3; k++) {
          // 显示成 255 的蒙版可以比 1 少一点；后面没有局部调整时前一个的输出不带抖动
          expect((out[i * 4 + k] - same[i * 4 + k]).abs(), lessThanOrEqualTo(1), reason: '(${i % kW}, ${i ~/ kW}) 通道 $k');
        }
        identical(same, all) ? asAll++ : asBase++;
      }
      expect(asAll, greaterThan(300));
      expect(asBase, greaterThan(kW * kH ~/ 4));
    }

    test('调过色的照片：比的是调色之后的颜色，不是原图的', () async {
      final (developed, c) = await pickOnDeveloped();
      final doc = of([c]);
      expect(await render(doc, purpose: DocPurpose.developedSample), developed);
      final band = colorRangeBand(c.metric, c.range);
      final shown = await render(doc, mask: l);
      final stats = compare(
        'developed',
        shown,
        (i) => spanAt(c, i, developed),
        (i) => colorRangeSelect(distanceAt(c, i, developed), band),
      );
      expect(stats['full'] as int, greaterThan(300));
      expect(stats['between'] as int, greaterThan(300));
      var apart = 0;
      for (var i = 0; i < kW * kH; i++) {
        if ((shown[i * 4 + 3] - 255 * colorRangeSelect(distanceAt(c, i), band)).abs() > 64) apart++;
      }
      expect(apart, greaterThan(300), reason: '拿原图的颜色比，结果应当差得开');

      // 效果用的也是这张图
      expectFollows(
        await render(doc),
        shown,
        await render(of(const [everywhere])),
        await render(docOf([before], develop: develop)),
      );
    });

    test('恢复历史画面的局部调整：蒙版用的也是调色之后的图', () async {
      final (_, c) = await pickOnDeveloped();
      final doc = of([c], restore: true);
      final all = await render(of(const [everywhere], restore: true));
      final base = await render(docOf([before], develop: develop));
      var changed = 0;
      for (var i = 0; i < kW * kH * 4; i++) {
        if ((all[i] - base[i]).abs() > 8) changed++;
      }
      expect(changed, greaterThan(kW * kH), reason: '快照的画面要和现在的差得开');
      expectFollows(await render(doc), await render(doc, mask: l), all, base);
    });

    test('组件多到一个 pass 折叠不完：先折叠的那一组用的也是调色之后的图', () async {
      final (_, c) = await pickOnDeveloped();
      // 处处是 0 的渐变（整张图都在起点之前）：加上去不改蒙版，只是把组件数撑过一个 pass 的容量
      final comps = <MaskComponent>[
        c,
        for (var i = 0; i < kMaskFoldComponents; i++)
          LinearGradientComponent(id: NodeId('c_none$i'), start: const Vec2(0, 5000), end: const Vec2(0, 6000)),
      ];
      final groups = maskFoldGroups(comps);
      expect(groups.length, 2);
      expect(groups.first, contains(c));
      final one = of([c]), many = of(comps);
      // 中间结果是 8 位的：蒙版最多差半级，效果跟着差不到 1 级
      void close(Uint8List a, Uint8List b, String what) {
        for (var i = 0; i < a.length; i++) {
          if ((a[i] - b[i]).abs() > 1) fail('$what：(${(i ~/ 4) % kW}, ${(i ~/ 4) ~/ kW}) 通道 ${i % 4}，${a[i]} 对 ${b[i]}');
        }
      }

      close(await render(many, mask: l), await render(one, mask: l), '蒙版显示');
      close(await render(many), await render(one), '效果');
    });

    test('tile ≡ 整图（效果和蒙版显示）', () async {
      final doc = docOf([localOf('l', [stroke, picked], {'exposure': 0.9})]);
      TileLayer.debugTileEdge = 96;
      TileLayer.debugSingleTileMaxEdge = 96;
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      expect(layer.tiles.length, greaterThan(4));
      expect(differing(await render(doc), layer, await tiles(DocRenderExecutor(shaders), doc)), 0);
      expect(differing(await render(doc, mask: l), layer, await tiles(DocRenderExecutor(shaders), doc, mask: l)), 0);
    });
  });

  group('④ 还没有取颜色', () {
    const l = NodeId('l');
    const empty = ColorRangeComponent(id: NodeId('col'));
    final stroke = brush('b', const [Vec2(60, 80), Vec2(300, 160), Vec2(420, 260)]);
    List<(String, int)> nodesOf(EditDocument doc, {NodeId? mask}) => [
      for (final n in DocGraphBuilder.build(doc, maskLocal: mask).nodes) (n.id, n.fp),
    ];

    for (final op in MaskOp.values) {
      for (final invert in [false, true]) {
        test('和画笔在一起（${op.name}${invert ? '，反相' : ''}）：图、键、画面、蒙版显示都和没有它一样', () async {
          final withIt = docOf([localOf('l', [stroke, empty.copyWith(op: op)], {'exposure': 0.9}, invert: invert)]);
          final without = docOf([localOf('l', [stroke], {'exposure': 0.9}, invert: invert)]);
          expect(nodesOf(withIt), nodesOf(without));
          expect(nodesOf(withIt, mask: l), nodesOf(without, mask: l));
          final layer = DocRenderExecutor.outputLayer(withIt, DocPurpose.viewport, 0);
          final ex = DocRenderExecutor(shaders);
          expect(await ex.tileKeys(request(withIt), layer.tiles), await ex.tileKeys(request(without), layer.tiles));
          final out = await render(withIt);
          expect(out, await render(without));
          expect(out, isNot(chartPx), reason: '画笔的效果还在');
          expect(await render(withIt, mask: l), await render(without, mask: l));
        });
      }
    }

    for (final invert in [false, true]) {
      test('只有它${invert ? '，反相' : ''}：整个局部调整不生效', () async {
        final doc = docOf([localOf('l', [empty.copyWith(op: MaskOp.add)], {'exposure': 0.9}, invert: invert)]);
        expect(nodesOf(doc), nodesOf(docOf(const [])));
        expect(await render(doc), chartPx);
        expect(DocGraphBuilder.build(doc, maskLocal: l).maskEnd, isEmpty, reason: '没有蒙版可以显示');
      });
    }

    test('取了一个颜色就生效', () async {
      final doc = docOf([localOf('l', [color('col', const [0])], {'exposure': 0.9})]);
      expect(nodesOf(doc).map((n) => n.$1), contains('range:l:col'));
      expect(await render(doc), isNot(chartPx));
    });
  });

  test('⑤ 缓存：改范围、加颜色、换运算，画笔不重画、不重新 warp；结果 ≡ 冷渲染', () async {
    TileLayer.debugTileEdge = 96;
    TileLayer.debugSingleTileMaxEdge = 96;
    final cache = TileCache(availableMemory: () => null);
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache);
    final stroke = brush('b', const [Vec2(60, 80), Vec2(300, 160), Vec2(420, 260)]);

    Future<int> step(String what, ColorRangeComponent c) async {
      final doc = docOf([localOf('l', [stroke, c], {'exposure': 0.8})]);
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final w0 = ex.debugRunsOf(DocNodeKind.coverageWarp), s0 = ex.debugStrokesDrawn;
      final t = await tiles(ex, doc);
      expect(differing(await render(doc), layer, t), 0, reason: what);
      expect(ex.debugStrokesDrawn - s0, what == '冷' ? greaterThan(0) : 0, reason: '$what：笔画不重画');
      return ex.debugRunsOf(DocNodeKind.coverageWarp) - w0;
    }

    final n = DocRenderExecutor.outputLayer(docOf(const []), DocPurpose.viewport, 0).tiles.length;
    final first = color('col', const [0], op: MaskOp.intersect);
    expect(await step('冷', first), n, reason: '画笔在每个 tile 上 warp 一次');
    expect(await step('范围', first.copyWith(range: 0.8)), 0);
    expect(await step('加颜色', first.copyWith(samples: [_sample(0), _sample(2)])), 0);
    expect(await step('运算和不透明度', first.copyWith(op: MaskOp.subtract, opacity: 0.6)), 0);
    expect(await step('改回来', first), 0);
  });
}
