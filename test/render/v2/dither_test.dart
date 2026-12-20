// 8 位量化的抖动（阶段 6 子步骤 i，`lib/render/dither.dart`、shader 里的 `quantize8`）。设备上也跑（设备套件的
// dither 组）：
//   flutter run test/device/render_v2_device_suite.dart -d <android 设备> --dart-define=SUITE=dither
//
// ① 没有改动的像素不变：不调色、只裁剪 / 旋转 90° 的文档，开着抖动与关着逐位相同；调色只动一部分像素时
//    （HSL 只动红色），别的像素一位都不变；
// ② 层级的 2×2 缩小（真值知道：四个纹素的平均）：正好在某一级上的不变，其余的只取相邻的两级，取上一级的比例
//    ≈ 小数部分；相邻像素之间抖动不相关；三个通道用同一个抖动值（灰的仍然是灰的）；
// ③ 调色：平色块 + 曝光。后面有局部调整时调色的输出带抖动：每块只有相邻的两级，均值 ≈ 真值（Dart 里按同一个
//    公式算），与关着抖动相比每个像素最多差 1 级。后面没有局部调整时它是最后一个 pass，不抖动：与关着逐位相同；
// ④ 色带（S5 的色带测试改成管线版）：平滑渐变 + 低噪声 → 降噪 → 曝光 +2 EV。关着抖动时 16×16 块的均值是台阶，
//    开着时贴着平滑的趋势；等值的长条消失；
// ⑤ 逐位：tile ≡ 整图（两种 tile 尺寸）、同一文档两次渲染相同、带缓存 ≡ 冷渲染、导出的块 ≡ 视口同一层；
// ⑥ 开关进键：开着和关着的结果不会从同一个缓存里互相拿到。
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/hsl_bands.dart';
import 'package:e4pix/render/dither.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/graph/v2/warp_pass.dart';
import 'package:e4pix/render/source_pyramid.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

Future<ui.Image> _image(Uint8List rgba, int w, int h) {
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

double _srgbToLinear(double c) => c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();
double _linearToSrgb(double c) => c <= 0.0031308 ? c * 12.92 : 1.055 * math.pow(c, 1 / 2.4) - 0.055;

/// 相关系数
double _corr(List<double> a, List<double> b) {
  final n = a.length;
  var ma = 0.0, mb = 0.0;
  for (var i = 0; i < n; i++) {
    ma += a[i];
    mb += b[i];
  }
  ma /= n;
  mb /= n;
  var sab = 0.0, saa = 0.0, sbb = 0.0;
  for (var i = 0; i < n; i++) {
    sab += (a[i] - ma) * (b[i] - mb);
    saa += (a[i] - ma) * (a[i] - ma);
    sbb += (b[i] - mb) * (b[i] - mb);
  }
  return sab / math.sqrt(math.max(saa * sbb, 1e-12));
}

void main() {
  late ShaderRegistry shaders;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
  });
  tearDown(() {
    debugDisableDither = false;
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
  });

  DocRenderRequest request(EditDocument doc, CanonicalSource source, {int lod = 0, DocPurpose purpose = DocPurpose.viewport}) =>
      DocRenderRequest(document: doc, purpose: purpose, source: source, outputLod: lod);

  /// 整层渲染一次。[dither] = false：关着抖动
  Future<(Uint8List, int, int)> whole(
    EditDocument doc,
    CanonicalSource source, {
    int lod = 0,
    bool dither = true,
    DocRenderExecutor? executor,
  }) async {
    debugDisableDither = !dither;
    try {
      final r = await (executor ?? DocRenderExecutor(shaders)).render(request(doc, source, lod: lod));
      try {
        return (await _bytes(r.image), r.image.width, r.image.height);
      } finally {
        r.dispose();
      }
    } finally {
      debugDisableDither = false;
    }
  }

  test('① 没有改动的像素不变：不调色、只裁剪 / 旋转 90° 的文档逐位不变；只动红色的调色不碰灰的像素', () async {
    const w = 384, h = 256;
    final image = await photoLikeSource(w, h, sensorNoise: 3);
    addTearDown(image.dispose);
    final source = CanonicalSource(image, sourceOf(w, h));
    final neutral = sampleDocs(w, h)['neutral']!;
    final docs = {
      '不调色': neutral,
      '旋转 90° + 整数裁剪': neutral.copyWith(
        geometry: const DocumentGeometry(
          orient: OrientGeometry(quarterTurns: 1),
          crop: CropBox(x: 0.125, y: 0.25, width: 0.5, height: 0.5),
        ),
      ),
      '翻转': neutral.copyWith(geometry: const DocumentGeometry(orient: OrientGeometry(flipH: true))),
    };
    final src = await _bytes(image);
    for (final e in docs.entries) {
      final on = await whole(e.value, source);
      final off = await whole(e.value, source, dither: false);
      expect(on.$1, off.$1, reason: e.key);
      if (e.key == '不调色') expect(on.$1, src, reason: '不调色的文档就是源图');
    }

    // 调色不是中性的（这个 pass 要跑），但它不改动灰的像素：这些像素要原样输出，不能因为 sRGB → 线性 → sRGB
    // 往返的浮点误差被抖动推到相邻的一级（quantize8Near）
    const gw = 256, gh = 64;
    final gray = Uint8List(gw * gh * 4);
    for (var y = 0; y < gh; y++) {
      for (var x = 0; x < gw; x++) {
        final o = (y * gw + x) * 4;
        // 上半：灰阶 0..255；下半：红色（会被 HSL 改动）
        if (y < gh ~/ 2) {
          gray[o] = gray[o + 1] = gray[o + 2] = x;
        } else {
          gray[o] = 200;
          gray[o + 1] = 40 + x ~/ 8;
          gray[o + 2] = 40;
        }
        gray[o + 3] = 255;
      }
    }
    final grayImage = await _image(gray, gw, gh);
    addTearDown(grayImage.dispose);
    final hsl = sampleDocs(gw, gh)['neutral']!.copyWith(
      develop: const DevelopParams(hsl: HslBands(lums: [-60, 0, 0, 0, 0, 0, 0, 0])),
    );
    final out = (await whole(hsl, CanonicalSource(grayImage, sourceOf(gw, gh)))).$1;
    var changedRed = 0;
    for (var y = 0; y < gh; y++) {
      for (var x = 0; x < gw; x++) {
        final o = (y * gw + x) * 4;
        if (y < gh ~/ 2) {
          expect(out.sublist(o, o + 4), gray.sublist(o, o + 4), reason: '灰 $x 被改动了');
        } else if (out[o] != gray[o]) {
          changedRed++;
        }
      }
    }
    expect(changedRed, greaterThan(gw * gh ~/ 4), reason: '红色应当被 HSL 改动（否则上面的比较量不到东西）');
  });

  // 阶段 6 审查的收尾，第 13 项。没有编辑过的文档只跑 warp（中性的调色不跑），warp 在图像模式下量化时带抖动：
  // 取样点正好落在纹素中心时结果就是那个纹素，不变。「正好」靠的是 geometry_warp.frag 里
  // `(c − 原点) * 比例`，比例 = 层的像素数 ÷ 层在 C 里的边长：没有几何时两个数相等，比例是 1。这个比例原来在
  // shader 里除（`texels / size`）。把除法做成 a·rcp(b) 的 GPU 上，对一部分尺寸（例如 6048、4024、7952）rcp 再乘
  // 回去不是 1（差一个 ulp）：位置在几千像素处偏万分之几个像素，高反差的边缘上双线性的结果偏离整数级百分之几级，
  // 超过抖动留的 1/64 级，就有像素被翻 ±1 级（手机的 Adreno 和开发机的 Windows GPU 上 6 个尺寸全部不同）。
  // 现在比例由 Dart 算好传进去（`warpSourceScale`，`uSrcScale`）。主机的软件光栅化器做的是精确的除法，渲染的
  // 用例在主机上修之前也通过：它们要在真机上看（设备套件的 dither 组）；主机上能看的是第一个用例
  group('① 补：没有编辑过的文档在这些层宽上逐位等于源图（1:1 的 tile 和导出）', () {
    test('比例由 Dart 算：层是源图的第 m 层时正好是 2^-m；a·rcp(b) 在这些宽度上不是', () {
      double f32(double v) => (Float32List(1)..[0] = v)[0];
      for (final w in const [6048, 4024, 7952]) {
        // GPU 上的毛病的 float32 模型：倒数精确舍入、再乘回去
        expect(f32(w * f32(1 / w)), isNot(1.0), reason: '$w：这个宽度上 w·(1 / w) 不是 1');
        for (final (sw, sh) in [(w, 520), (520, w), (w + 1, 521), (w - 1, 519)]) {
          final info = sourceOf(sw, sh);
          for (var m = 0; m <= 4; m++) {
            final (sx, sy) = warpSourceScale(DocRenderExecutor.levelFrame(info, m));
            expect(sx, 1 / (1 << m), reason: '$sw × $sh 的第 $m 层，x');
            expect(sy, 1 / (1 << m), reason: '$sw × $sh 的第 $m 层，y');
          }
        }
      }
      // 不是源图层级的层（覆盖率的 frame）：float32 的两个数的精确舍入的商
      const cov = RasterFrame(ui.Rect.fromLTWH(-37.5, 12.25, 6048.5, 4024.75), 1513, 1007);
      final (cx, cy) = warpSourceScale(cov);
      expect(cx, f32(f32(1513) / f32(6048.5)));
      expect(cy, f32(f32(1007) / f32(4024.75)));
    });

    /// 黑白相间（每个像素与四邻都差 255）的图
    Future<ui.Image> checker(int w, int h) {
      final px = Uint8List(w * h * 4);
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          final v = ((x ^ y) & 1) == 0 ? 0 : 255;
          final i = (y * w + x) * 4;
          px[i] = v;
          px[i + 1] = v;
          px[i + 2] = v;
          px[i + 3] = 255;
        }
      }
      final c = Completer<ui.Image>();
      ui.decodeImageFromPixels(px, w, h, ui.PixelFormat.rgba8888, c.complete);
      return c.future;
    }

    // 审查点名的三个宽度，各作一次层宽、一次层高（另一边 520：够两排 tile，不占多少显存）
    for (final (w, h) in const [(6048, 520), (4024, 520), (7952, 520), (520, 6048), (520, 4024), (520, 7952)]) {
      test('$w × $h', () async {
        final image = await checker(w, h);
        addTearDown(image.dispose);
        final src = await _bytes(image);
        final info = sourceOf(w, h);
        final source = CanonicalSource(image, info);
        final doc = EditDocument(source: info);
        // 没有编辑过的文档跑的就是 warp 这一个 pass
        final manifest = DocRenderExecutor.plan(doc, DocPurpose.viewport, outputLod: 0);
        expect(manifest.nodes.map((n) => n.kind), contains(DocNodeKind.geometryWarp));

        // 1:1 的 tile（按 tile 渲染：视口放大到 1:1 时看到的）
        final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
        final tiles = <TileId, ui.Image>{};
        final ex = DocRenderExecutor(shaders);
        await ex.renderTiles(request(doc, source), layer.tiles, (id, img) => tiles[id] = img);
        expect(ex.debugRunsOf(DocNodeKind.geometryWarp), tiles.length, reason: '每个 tile 跑一次 warp（它没有被当成恒等跳过）');
        var bad = 0;
        (int, int, int, int)? first;
        for (final e in tiles.entries) {
          final r = layer.rectOf(e.key);
          final t = await _bytes(e.value);
          e.value.dispose();
          for (var y = 0; y < r.height; y++) {
            for (var x = 0; x < r.width; x++) {
              final a = ((r.top + y) * w + r.left + x) * 4, b = (y * r.width + x) * 4;
              if (src[a] != t[b] || src[a + 1] != t[b + 1] || src[a + 2] != t[b + 2]) {
                bad++;
                first ??= (r.left + x, r.top + y, src[a], t[b]);
              }
            }
          }
        }
        expect(bad, 0, reason: '1:1 的 tile 有 $bad 个像素与源图不同；第一个：$first（x, y, 源图, 渲染）');

        // 导出（逐块）
        final out = await Exporter.renderPixels(shaders: shaders, document: doc, source: source);
        try {
          final px = out.pixels.bytes;
          var diff = 0;
          for (var i = 0; i < src.length; i += 4) {
            if (src[i] != px[i] || src[i + 1] != px[i + 1] || src[i + 2] != px[i + 2]) diff++;
          }
          expect(diff, 0, reason: '导出有 $diff 个像素与源图不同');
        } finally {
          out.pixels.dispose();
        }
      });
    }
  });

  test('② 层级缩小：整数级不变，其余只取相邻两级、取上一级的比例 ≈ 小数部分；抖动之间不相关', () async {
    const w = 512, h = 384;
    final rnd = math.Random(11);
    final px = Uint8List(w * h * 4);
    for (var i = 0; i < w * h; i++) {
      // 窄的取值范围：四个值的平均里各种小数都多
      for (var c = 0; c < 3; c++) {
        px[i * 4 + c] = 100 + rnd.nextInt(6);
      }
      px[i * 4 + 3] = 255;
    }
    final image = await _image(px, w, h);
    addTearDown(image.dispose);
    final half = await pyramidDown(shaders, image);
    addTearDown(half.dispose);
    final out = await _bytes(half);
    const hw = w ~/ 2, hh = h ~/ 2;
    // 按小数部分（0、¼、½、¾）统计
    final total = List.filled(4, 0), up = List.filled(4, 0);
    final decisions = [for (var c = 0; c < 3; c++) Float64List(hw * hh)];
    final isHalf = Uint8List(hw * hh * 3);
    for (var y = 0; y < hh; y++) {
      for (var x = 0; x < hw; x++) {
        for (var c = 0; c < 3; c++) {
          var sum = 0;
          for (final (dx, dy) in const [(0, 0), (1, 0), (0, 1), (1, 1)]) {
            sum += px[((2 * y + dy) * w + 2 * x + dx) * 4 + c];
          }
          final lo = sum ~/ 4, frac = sum % 4;
          final q = out[(y * hw + x) * 4 + c];
          expect(q == lo || (frac != 0 && q == lo + 1), isTrue, reason: '($x, $y) 通道 $c：平均 ${sum / 4}，得到 $q');
          total[frac]++;
          if (q == lo + 1) up[frac]++;
          decisions[c][y * hw + x] = (q - lo).toDouble();
          if (frac == 2) isHalf[(y * hw + x) * 3 + c] = 1;
        }
      }
    }
    expect(up[0], 0, reason: '正好在某一级上的值不动');
    // ±(0.5 − 1/64) 级的均匀抖动：取上一级的概率 = (f − 1/64) / (1 − 1/32)
    for (var f = 1; f < 4; f++) {
      final p = up[f] / total[f], want = (f / 4 - 1 / 64) / (1 - 1 / 32);
      expect(total[f], greaterThan(20000));
      expect(p, closeTo(want, 0.012), reason: '小数部分 ${f / 4}：${up[f]} / ${total[f]}');
    }
    // 小数部分是 ½ 的像素：取整方向 = 抖动的符号。相邻像素之间、通道之间不相关
    List<double> pick(int c, int dx, int dy, {required bool shifted, int c2 = -1}) {
      final outv = <double>[];
      final cc = c2 < 0 ? c : c2;
      for (var y = 0; y < hh - dy; y++) {
        for (var x = 0; x < hw - dx; x++) {
          final a = y * hw + x, b = (y + dy) * hw + x + dx;
          if (isHalf[a * 3 + c] == 0 || isHalf[b * 3 + cc] == 0) continue;
          outv.add(shifted ? decisions[cc][b] : decisions[c][a]);
        }
      }
      return outv;
    }

    for (final (dx, dy) in const [(1, 0), (0, 1), (1, 1), (2, 0), (0, 2)]) {
      final r = _corr(pick(0, dx, dy, shifted: false), pick(0, dx, dy, shifted: true));
      expect(r.abs(), lessThan(0.05), reason: '相邻像素 ($dx, $dy) 的相关系数 $r');
    }
    // 三个通道用同一个抖动值：小数部分相同的两个通道取整方向相同
    final a = pick(0, 0, 0, shifted: false, c2: 1), b = pick(0, 0, 0, shifted: true, c2: 1);
    expect(a.length, greaterThan(2000));
    expect(a, b, reason: '同一个像素里小数部分都是 ½ 的 R、G 应当取同一个方向');

    // 关着抖动：四舍五入（½ 向上）
    debugDisableDither = true;
    final plain = await pyramidDown(shaders, image);
    addTearDown(plain.dispose);
    final pb = await _bytes(plain);
    var maxDiff = 0;
    for (var i = 0; i < pb.length; i++) {
      maxDiff = math.max(maxDiff, (pb[i] - out[i]).abs());
    }
    expect(maxDiff, 1, reason: '与四舍五入相比每个像素最多差 1 级');
  });

  test('③ 调色：平色块 + 曝光，每块只有相邻两级，均值 ≈ 真值，与关着抖动最多差 1 级；最后一个 pass 不抖动', () async {
    const cell = 64, nx = 6, ny = 4, w = cell * nx, h = cell * ny;
    final rnd = math.Random(5);
    final colors = [
      for (var i = 0; i < nx * ny; i++) [20 + rnd.nextInt(150), 20 + rnd.nextInt(150), 20 + rnd.nextInt(150)],
    ];
    final px = Uint8List(w * h * 4);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final col = colors[(y ~/ cell) * nx + x ~/ cell];
        final o = (y * w + x) * 4;
        px[o] = col[0];
        px[o + 1] = col[1];
        px[o + 2] = col[2];
        px[o + 3] = 255;
      }
    }
    final image = await _image(px, w, h);
    addTearDown(image.dispose);
    final source = CanonicalSource(image, sourceOf(w, h));
    // 一个生效、但在画面里覆盖率处处为 0 的局部调整（渐变在画面右边 4000 px 之外）：它不改任何像素，
    // 只让调色不是最后一个 pass
    final far = localOf('l_far', [
      const LinearGradientComponent(id: NodeId('c_far'), start: Vec2(w + 4000.0, 0), end: Vec2(w + 5000.0, 0)),
    ], {'exposure': 0.5});
    for (final ev in [0.37, -0.8, 1.6]) {
      final last = sampleDocs(w, h)['neutral']!.copyWith(develop: DevelopParams(exposure: ev));
      expect((await whole(last, source)).$1, (await whole(last, source, dither: false)).$1,
          reason: '曝光 $ev：调色是最后一个 pass 时不抖动');
      final doc = last.copyWith(locals: [far]);
      final on = (await whole(doc, source)).$1;
      final off = (await whole(doc, source, dither: false)).$1;
      expect(off, (await whole(last, source, dither: false)).$1, reason: '那个局部调整不改像素');
      var maxDiff = 0;
      for (var i = 0; i < on.length; i++) {
        maxDiff = math.max(maxDiff, (on[i] - off[i]).abs());
      }
      expect(maxDiff, 1, reason: '曝光 $ev：与四舍五入相比每个像素最多差 1 级');
      var worst = 0.0;
      for (var b = 0; b < nx * ny; b++) {
        for (var c = 0; c < 3; c++) {
          // 真值：sRGB → 线性 → 乘 2^EV → 钳 → 编码（调色里别的步骤都是中性的）
          final t = 255 * _linearToSrgb((_srgbToLinear(colors[b][c] / 255) * math.pow(2, ev)).clamp(0.0, 1.0));
          var sum = 0, lo = 255, hi = 0;
          for (var y = 0; y < cell; y++) {
            for (var x = 0; x < cell; x++) {
              final v = on[(((b ~/ nx) * cell + y) * w + (b % nx) * cell + x) * 4 + c];
              sum += v;
              lo = math.min(lo, v);
              hi = math.max(hi, v);
            }
          }
          expect(hi - lo, lessThanOrEqualTo(1), reason: '曝光 $ev 色块 $b 通道 $c：$lo..$hi');
          expect(lo, greaterThanOrEqualTo((t - 0.02).floor()));
          expect(hi, lessThanOrEqualTo((t + 0.02).ceil()));
          final mean = sum / (cell * cell);
          worst = math.max(worst, (mean - t).abs());
        }
      }
      // 4096 个像素的均值：抽样误差 ≤ 0.008 级，抖动留的余量带来的偏差 ≤ 0.016 级
      expect(worst, lessThan(0.06), reason: '曝光 $ev：色块均值与真值最大差 $worst 级');
    }
  });

  group('④ 色带：平滑渐变 + 低噪声 → 降噪 → 曝光 +2 EV', () {
    const w = 1024, h = 128;

    /// 天空一样的渐变：1024 px 里变 12 级（约 85 px 一级），每个通道加标准差 0.7 级的独立噪声
    Future<ui.Image> sky() {
      final rnd = math.Random(21);
      double gauss() {
        var t = 0.0;
        for (var i = 0; i < 12; i++) {
          t += rnd.nextDouble();
        }
        return t - 6;
      }

      final px = Uint8List(w * h * 4);
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          final g = 30 + 12.0 * x / w + 1.5 * y / h;
          final o = (y * w + x) * 4;
          px[o] = (g - 8 + 0.7 * gauss()).round().clamp(0, 255);
          px[o + 1] = (g + 0.7 * gauss()).round().clamp(0, 255);
          px[o + 2] = (g + 14 + 0.7 * gauss()).round().clamp(0, 255);
          px[o + 3] = 255;
        }
      }
      return _image(px, w, h);
    }

    /// 绿色通道：16×16 块的均值对它的二次趋势（每一行块各自拟合）的残差的均方根；相邻两块均值之差的最大值
    /// （台阶的高度：平滑的渐变上相邻块只差一个斜率）；中间一行里最长的等值段
    ({double rms, double step, int run}) banding(Uint8List bytes) {
      const b = 16;
      final bw = w ~/ b, bh = h ~/ b;
      var sq = 0.0, n = 0, step = 0.0;
      for (var by = 0; by < bh; by++) {
        final m = Float64List(bw);
        for (var bx = 0; bx < bw; bx++) {
          var s = 0;
          for (var y = 0; y < b; y++) {
            for (var x = 0; x < b; x++) {
              s += bytes[((by * b + y) * w + bx * b + x) * 4 + 1];
            }
          }
          m[bx] = s / (b * b);
        }
        // 二次最小二乘（x 归一化到 [−1, 1]）
        var s0 = 0.0, s1 = 0.0, s2 = 0.0, s3 = 0.0, s4 = 0.0, t0 = 0.0, t1 = 0.0, t2 = 0.0;
        for (var i = 0; i < bw; i++) {
          final x = 2 * i / (bw - 1) - 1;
          s0 += 1;
          s1 += x;
          s2 += x * x;
          s3 += x * x * x;
          s4 += x * x * x * x;
          t0 += m[i];
          t1 += m[i] * x;
          t2 += m[i] * x * x;
        }
        // 解 3×3 的正规方程（克莱姆法则）
        double det(double a, double b, double c, double d, double e, double f, double g, double h, double i) =>
            a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g);
        final d0 = det(s0, s1, s2, s1, s2, s3, s2, s3, s4);
        final c0 = det(t0, s1, s2, t1, s2, s3, t2, s3, s4) / d0;
        final c1 = det(s0, t0, s2, s1, t1, s3, s2, t2, s4) / d0;
        final c2 = det(s0, s1, t0, s1, s2, t1, s2, s3, t2) / d0;
        // 两头各去掉 2 块（降噪在图像边上钳边）
        for (var i = 2; i < bw - 2; i++) {
          final x = 2 * i / (bw - 1) - 1;
          final r = m[i] - (c0 + c1 * x + c2 * x * x);
          sq += r * r;
          n++;
          if (i + 1 < bw - 2) step = math.max(step, (m[i + 1] - m[i]).abs());
        }
      }
      var run = 1, best = 1;
      const row = h ~/ 2;
      for (var x = 1; x < w; x++) {
        final same = bytes[(row * w + x) * 4 + 1] == bytes[(row * w + x - 1) * 4 + 1];
        run = same ? run + 1 : 1;
        best = math.max(best, run);
      }
      return (rms: math.sqrt(sq / n), step: step, run: best);
    }

    test('关着抖动是台阶，开着贴着平滑的趋势', () async {
      final image = await sky();
      addTearDown(image.dispose);
      final source = CanonicalSource(image, sourceOf(w, h));
      final doc = sampleDocs(w, h)['neutral']!.copyWith(
        develop: const DevelopParams(denoiseLuma: 100, denoiseColor: 100, exposure: 2),
      );
      final on = banding((await whole(doc, source)).$1);
      final off = banding((await whole(doc, source, dither: false)).$1);
      // 对比：每个 pass 都抖动（调色是最后一个 pass，平时它四舍五入）
      debugDitherLastPass = true;
      addTearDown(() => debugDitherLastPass = false);
      final every = banding((await whole(doc, source)).$1);
      debugDitherLastPass = false;
      String f(({double rms, double step, int run}) s) =>
          '残差 ${s.rms.toStringAsFixed(3)} 级、相邻块最大差 ${s.step.toStringAsFixed(2)} 级、最长等值段 ${s.run} px';
      // ignore: avoid_print
      print('色带：关着抖动 ${f(off)}；开着 ${f(on)}；每个 pass 都抖动 ${f(every)}');
      expect(off.rms, greaterThan(0.3), reason: '关着抖动时应当有台阶（否则这个用例量不到东西）');
      expect(off.step, greaterThan(1.0));
      expect(off.run, greaterThan(24));
      // 台阶没有了：相邻块的均值只差一个斜率（这里 0.33 级 / 块）加一点起伏；等值的长条断开了
      expect(on.step, lessThan(off.step * 0.6));
      expect(on.run, lessThan(off.run ~/ 2));
      // 均值：最后一次量化是四舍五入，留下不到半级的平缓起伏（每个 pass 都抖动时没有）；比台阶小
      expect(on.rms, lessThan(off.rms * 0.75));
      expect(every.rms, lessThan(off.rms * 0.5));
    });
  });

  group('⑤ 逐位', () {
    const w = 640, h = 448;
    late ui.Image image;
    late CanonicalSource source;
    late EditDocument doc;

    setUpAll(() async {
      image = await photoLikeSource(w, h, sensorNoise: 2);
      source = CanonicalSource(image, sourceOf(w, h));
      final cx = w / 2, cy = h / 2;
      // 每个带抖动的 pass 都在：降噪、几何（需要插值）、调色、两个局部调整
      doc = sampleDocs(w, h)['neutral']!.copyWith(
        develop: const DevelopParams(denoiseLuma: 70, denoiseColor: 50, exposure: 1.2, contrast: 15),
        geometry: const DocumentGeometry(
          orient: OrientGeometry(straighten: 2.5),
          crop: CropBox(x: 0.05, y: 0.06, width: 0.9, height: 0.88),
        ),
        locals: [
          localOf('l_a', [
            LinearGradientComponent(id: const NodeId('c_a'), start: Vec2(cx, h * 0.1), end: Vec2(cx + 30, h * 0.7)),
          ], {'exposure': 0.9}),
          localOf('l_b', [
            BrushComponent(
              id: const NodeId('c_b'),
              strokes: [
                strokeOf('s1', [Vec2(cx - 180, cy - 40), Vec2(cx + 150, cy + 60)], radius: 60, hardness: 0.3),
              ],
            ),
          ], {'exposure': -0.7, 'saturation': 30}),
        ],
      );
    });
    tearDownAll(() => image.dispose());

    Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor ex, EditDocument d, {DocPurpose purpose = DocPurpose.viewport}) async {
      final layer = DocRenderExecutor.outputLayer(d, purpose, 0);
      final images = <TileId, ui.Image>{};
      try {
        await ex.renderTiles(request(d, source, purpose: purpose), layer.tiles, (id, img) => images[id] = img);
        return {for (final e in images.entries) e.key: await _bytes(e.value)};
      } finally {
        for (final img in images.values) {
          img.dispose();
        }
      }
    }

    int differing((Uint8List, int, int) whole, TileLayer layer, Map<TileId, Uint8List> t) {
      final (wb, ww, _) = whole;
      var n = 0;
      for (final e in t.entries) {
        final r = layer.rectOf(e.key);
        for (var y = 0; y < r.height; y++) {
          for (var x = 0; x < r.width; x++) {
            final a = ((r.top + y) * ww + r.left + x) * 4, b = (y * r.width + x) * 4;
            for (var c = 0; c < 4; c++) {
              if (wb[a + c] != e.value[b + c]) {
                n++;
                break;
              }
            }
          }
        }
      }
      return n;
    }

    test('tile ≡ 整图（两种 tile 尺寸）；两次渲染相同；抖动确实起了作用', () async {
      final first = await whole(doc, source);
      final second = await whole(doc, source);
      expect(second.$1, first.$1, reason: '同一文档两次渲染');
      final off = await whole(doc, source, dither: false);
      var changed = 0;
      for (var i = 0; i < first.$1.length; i++) {
        if (first.$1[i] != off.$1[i]) changed++;
      }
      expect(changed, greaterThan(first.$1.length ~/ 20), reason: '开着和关着应当不同（否则下面的比较量不到抖动）');
      for (final edge in [96, 160]) {
        TileLayer.debugTileEdge = edge;
        TileLayer.debugSingleTileMaxEdge = edge;
        final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
        expect(layer.tiles.length, greaterThan(6));
        final t = await tiles(DocRenderExecutor(shaders), doc);
        expect(differing(first, layer, t), 0, reason: 'tile 边长 $edge');
      }
    });

    test('带缓存 ≡ 冷渲染：改曝光再改回来、从缓存接着画的 tile 与冷的逐位相同', () async {
      TileLayer.debugTileEdge = 128;
      TileLayer.debugSingleTileMaxEdge = 128;
      final cache = TileCache(budgetBytes: 256 << 20);
      addTearDown(cache.clear);
      final ex = DocRenderExecutor(shaders, cache: cache);
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      await tiles(ex, doc);
      final other = doc.copyWith(develop: doc.develop.copyWith(exposure: 0.3));
      final warm = await tiles(ex, other); // warp 的结果、蒙版来自缓存
      final cold = await whole(other, source);
      expect(differing(cold, layer, warm), 0);
      final back = await tiles(ex, doc);
      expect(differing(await whole(doc, source), layer, back), 0);
    });

    test('导出的块 ≡ 视口同一层的 tile', () async {
      TileLayer.debugTileEdge = 128;
      TileLayer.debugSingleTileMaxEdge = 128;
      final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 0);
      final view = await whole(doc, source);
      final ex = DocRenderExecutor(shaders);
      final rects = [
        const TileRect(0, 0, 200, 150),
        TileRect(200, 0, layer.bounds.width, 150),
        TileRect(0, 150, layer.bounds.width, layer.bounds.height),
      ];
      final out = <TileRect, Uint8List>{};
      await ex.renderRegions(
        DocRenderRequest(document: doc, purpose: DocPurpose.export, source: source),
        [rects.sublist(0, 2), rects.sublist(2)],
        (rect, img) async => out[rect] = await _bytes(img),
      );
      expect(out.length, rects.length);
      for (final r in rects) {
        final block = out[r]!;
        for (var y = 0; y < r.height; y++) {
          for (var x = 0; x < r.width; x++) {
            final a = ((r.top + y) * view.$2 + r.left + x) * 4, b = (y * r.width + x) * 4;
            for (var c = 0; c < 4; c++) {
              if (view.$1[a + c] != block[b + c]) {
                fail('块 $r 的 ($x, $y)：视口 ${view.$1.sublist(a, a + 4)}，导出 ${block.sublist(b, b + 4)}');
              }
            }
          }
        }
      }
    });
  });

  test('⑦ 恢复历史画面在局部调整的链里：有它调色就抖动；它后面还有局部调整时自己抖动，是最后一个时不抖动；盐按链里的下标', () async {
    DocGraphBuilder.historyRestoreEnabled = true;
    addTearDown(() => DocGraphBuilder.historyRestoreEnabled = false);
    const w = 256, h = 192;
    final image = await photoLikeSource(w, h);
    addTearDown(image.dispose);
    final source = CanonicalSource(image, sourceOf(w, h));
    const snapId = NodeId('h_d');
    // 蒙版处处为 0（渐变在画面右边之外）、处处为 1（在左边之外）的组件
    LinearGradientComponent zero(String id) =>
        LinearGradientComponent(id: NodeId(id), start: const Vec2(w + 4000.0, 0), end: const Vec2(w + 5000.0, 0));
    LinearGradientComponent one(String id) =>
        LinearGradientComponent(id: NodeId(id), start: const Vec2(-600, 0), end: const Vec2(-300, 0));
    LocalAdjustment far(String id) => localOf(id, [zero('c_$id')], {'exposure': 0.5});
    LocalAdjustment restore(String id, MaskComponent c, {double amount = 1}) =>
        LocalAdjustment(id: NodeId(id), amount: amount, components: [c], effect: const HistoryRestoreEffect(snapId));
    EditDocument doc(List<LocalAdjustment> locals) => EditDocument(
      source: sourceOf(w, h),
      develop: const DevelopParams(exposure: 0.37),
      locals: locals,
      snapshots: {
        snapId: HistorySnapshot(
          label: 'd',
          at: DateTime.utc(2026, 2, 1),
          fromRevision: 1,
          develop: const DevelopParams(exposure: 1.1, saturation: 30),
        ),
      },
    );

    // 调色带抖动的输出：后面有一个不改像素的参数局部调整
    final developed = (await whole(doc([far('l_f')]), source)).$1;
    expect(developed, isNot((await whole(doc(const []), source)).$1), reason: '调色不是最后一个 pass 时抖动');
    expect((await whole(doc([restore('l_h', zero('c_z'))]), source)).$1, developed, reason: '链里只有恢复历史画面时调色同样抖动');

    final sub = doc(const []).snapshotDocumentWithLocals(snapId)!;
    final r = await DocRenderExecutor(shaders).render(request(sub, source, purpose: DocPurpose.historyRestoreSource));
    final snap = await _bytes(r.image);
    r.dispose();

    /// 离没有取整的 mix(调色的输出, 快照, 0.3) 最远多少级
    double worst(Uint8List out) {
      var m = 0.0;
      for (var i = 0; i < out.length; i += 4) {
        for (var c = 0; c < 3; c++) {
          m = math.max(m, (out[i + c] - (0.7 * developed[i + c] + 0.3 * snap[i + c])).abs());
        }
      }
      return m;
    }

    final last = (await whole(doc([restore('l_h', one('c_o'), amount: 0.3)]), source)).$1;
    expect(worst(last), lessThanOrEqualTo(0.5 + 0.13), reason: '最后一个 pass 不抖动：就是四舍五入');
    final mid = (await whole(doc([restore('l_h', one('c_o'), amount: 0.3), far('l_f')]), source)).$1;
    expect(worst(mid), inExclusiveRange(0.5 + 0.13, 1.0), reason: '后面还有局部调整：带抖动');
    final second = (await whole(doc([far('l_f0'), restore('l_h', one('c_o'), amount: 0.3), far('l_f')]), source)).$1;
    expect(worst(second), inExclusiveRange(0.5 + 0.13, 1.0));
    expect(second, isNot(mid), reason: '排第二个时用的是另一个盐');

    // 排在它后面的参数局部调整的下标把它也数进去：与前面换成一个参数局部调整时逐位相同
    final everywhere = localOf('l_p', [one('c_p')], {'exposure': 0.5});
    final afterRestore = (await whole(doc([restore('l_h', zero('c_z')), everywhere, far('l_f')]), source)).$1;
    final afterParams = (await whole(doc([far('l_f0'), everywhere, far('l_f')]), source)).$1;
    expect(afterRestore, afterParams);
  });

  test('⑥ 开关进键：开着和关着的键不同', () async {
    const w = 384, h = 256;
    final image = await photoLikeSource(w, h);
    addTearDown(image.dispose);
    final doc = sampleDocs(w, h)['develop']!;
    final ex = DocRenderExecutor(shaders);
    Map<String, int> keys(CanonicalSource s) => ex.debugKeys(request(doc, s));
    final source = CanonicalSource(image, sourceOf(w, h));
    final on = keys(source);
    debugDisableDither = true;
    final off = keys(source);
    debugDisableDither = false;
    expect(on.keys, off.keys);
    for (final k in on.keys) {
      expect(on[k], isNot(off[k]), reason: k);
    }
    expect(keys(source), on);
  });
}
