// 对齐矩阵完整版（§3.2.9 ①，阶段 5b 验收）：画笔、线性渐变、径向渐变、SAM、智能选区、修饰笔画
// 与内容对齐，换几何后复测。
//
// 源图 240×160，R、G 编码像素自身的坐标：从任意输出像素都能反查它显示的是哪个源像素（双线性
// 采样下解码值 + 0.5 就是 C 坐标）。8 位只有整像素精度，另渲染两张三角波编码的细坐标图，合起来
// 解出约 1/15 px（`renderShown`；只用整像素时，桶形 / 枕形且不拉直的配置里量化误差在物体两端各自
// 相关，期望质心偏 0.6–0.9 px，渲染本身只差 0.1 px）。物体 A 是偏心的 L 形；诱饵 B 在 A 关于中心的
// 对称位置，形状不同。
//
// 几何配置：方向 4 × 翻转 4 × 拉直 {0°, 7.5°} × 裁剪框 {全幅, 偏心} × 透视 {无, 梯形} ×
// 镜头 {无, 桶形, 枕形, 胡子形} = 512 种（§3.2.9 写的 768 算错了，组合相同）。日常跑分层抽样的
// 96 种（镜头 × 透视 × 方向 32 组，每组轮换 3 种翻转 / 拉直 / 裁剪框）；设置 E4PIX_FULL_MATRIX=1
// 跑全部 512 种（每晚）。
//
// 流程（每种配置 G1）：
// 1. 通过用户路径（显示坐标 → ViewTransform → GeometryChain.toCanonical）在 A 上创建标注：
//    一笔画笔；线性渐变的两个锚点在 A 的两个角；以 A 的中心为中心的径向渐变；在 A 上点一下 SAM 和
//    智能选区（确定性的假分割器 =「guide 上种子所在的、内容属于 A 的连通区域」）；一笔仿制
//    （把 B 的内容盖到 A 上）。另有一份文档带一笔与 A 无关的修饰笔画，SAM / 智能选区的 guide
//    含修饰（§3.5.8：有修饰笔画时选区要跟随镜头变化）。
// 2. 用 maskView / full 渲染，用坐标图逐像素检查：
//    - 画笔、SAM、智能选区：离边界 ≥ 2 px 的样本里，覆盖率 > 0.5 与「该像素显示的内容在标注里」的
//      一致率 ≥ 99%；覆盖率质心误差 ≤ 0.5 px；诱饵 B 上覆盖为 0；
//    - 仿制：点击处显示的是 B 的内容（目标 + 偏移），误差 ≤ 1.5 px；
//    - 线性渐变：t = 0.5 的等值线在输出里是直线（拟合残差 < 0.5 px），经过两个锚点前向映射后的中点；
//    - 径向渐变：拟合出的椭圆长短轴之比等于存储值（相对误差 ≤ 2%），中心在锚点前向映射处（≤ 0.5 px）。
// 3. 不碰标注，把几何换成 G2（镜头、方向、翻转、透视都换）后再验一次：标注跟着内容走。
//
// 阶段 3 的子集（annotation_alignment_test.dart）在旧管线上按每次中间量化放宽了 0.5 px；新管线
// 只采样一次，这里用 §3.2.9 的原判据。

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/geometry/view_transform.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';

import '../../helpers/alignment_v2_helpers.dart';
import '../../helpers/render_helpers.dart';

const lenses = <String, LensCorrectionParams>{
  '无镜头': LensCorrectionParams(),
  '桶形': LensCorrectionParams(distortionEnabled: true, distortionK1: -0.08),
  '枕形': LensCorrectionParams(distortionEnabled: true, distortionK1: 0.05),
  '胡子形': LensCorrectionParams(distortionEnabled: true, distortionK1: -0.10, distortionK2: 0.12),
};
const perspectives = <String, PerspectiveParams>{
  '无透视': PerspectiveParams(),
  '梯形': PerspectiveParams(topLeftX: 0.08, topRightX: -0.08),
};

/// 裁剪框选整数像素友好的值（oriented 240×160 或 160×240 下都落在整像素）
const crops = [CropBox.full, CropBox(x: 0.1, y: 0.05, width: 0.8, height: 0.85)];

final class Config {
  final String lens;
  final String persp;
  final OrientGeometry orient;
  final CropBox crop;
  const Config(this.lens, this.persp, this.orient, this.crop);

  DocumentGeometry get geometry =>
      DocumentGeometry(lens: lenses[lens]!, perspective: perspectives[persp]!, orient: orient, crop: crop);

  /// G2：镜头、方向、翻转、透视都换
  Config get g2 {
    final ls = lenses.keys.toList(), ps = perspectives.keys.toList();
    return Config(
      ls[(ls.indexOf(lens) + 1) % ls.length],
      ps[(ps.indexOf(persp) + 1) % ps.length],
      OrientGeometry(
        quarterTurns: (orient.quarterTurns + 1) % 4,
        flipH: !orient.flipH,
        flipV: orient.flipV,
        straighten: orient.straighten == 0 ? 7.5 : 0,
      ),
      crop == CropBox.full ? crops[1] : CropBox.full,
    );
  }

  @override
  String toString() =>
      '$lens/$persp/q${orient.quarterTurns}${orient.flipH ? 'H' : ''}${orient.flipV ? 'V' : ''}'
      '/st${orient.straighten}/${crop == CropBox.full ? '全幅' : '偏心'}';
}

List<Config> allConfigs() => [
  for (final l in lenses.keys)
    for (final p in perspectives.keys)
      for (var q = 0; q < 4; q++)
        for (final fh in [false, true])
          for (final fv in [false, true])
            for (final st in [0.0, 7.5])
              for (final c in crops)
                Config(l, p, OrientGeometry(quarterTurns: q, flipH: fh, flipV: fv, straighten: st), c),
];

/// 分层抽样：镜头 × 透视 × 方向 32 组，每组轮换 3 种（翻转、拉直、裁剪框）
List<Config> dailyConfigs() {
  final out = <Config>[];
  var g = 0;
  for (final l in lenses.keys) {
    for (final p in perspectives.keys) {
      for (var q = 0; q < 4; q++) {
        for (var k = 0; k < 3; k++) {
          final v = (g * 3 + k) % 16;
          out.add(
            Config(
              l,
              p,
              OrientGeometry(quarterTurns: q, flipH: v & 1 == 1, flipV: v & 2 == 2, straighten: v & 4 == 4 ? 7.5 : 0),
              crops[(v >> 3) & 1],
            ),
          );
        }
        g++;
      }
    }
  }
  return out;
}

/// 笔尖衰减（与 dab_coverage.frag 相同，忽略 1 px 抗锯齿）
double tip(double d, double r, double h) {
  final inner = r * h;
  if (d <= inner) return 1;
  if (d >= r) return 0;
  final t = (d - inner) / (r - inner);
  return 1 - t * t * (3 - 2 * t);
}

double distToPolyline(Vec2 p, List<Vec2> pts) {
  var best = double.infinity;
  for (var i = 0; i + 1 < pts.length; i++) {
    final a = pts[i], ab = pts[i + 1] - a;
    final l2 = ab.dot(ab);
    final t = l2 == 0 ? 0.0 : ((p - a).dot(ab) / l2).clamp(0.0, 1.0);
    best = math.min(best, (p - (a + ab * t)).length);
  }
  return best;
}

/// 输出里覆盖率 = 0.5 的等值线点（行、列方向的线性插值交点）
List<Vec2> isoPoints(Uint8List cov, int w, int h) {
  double c(int x, int y) => cov[(y * w + x) * 4 + 3] / 255;
  final out = <Vec2>[];
  for (var y = 0; y < h; y++) {
    for (var x = 0; x + 1 < w; x++) {
      final a = c(x, y), b = c(x + 1, y);
      if ((a - 0.5) * (b - 0.5) < 0) out.add(Vec2(x + 0.5 + (0.5 - a) / (b - a), y + 0.5));
    }
  }
  for (var x = 0; x < w; x++) {
    for (var y = 0; y + 1 < h; y++) {
      final a = c(x, y), b = c(x, y + 1);
      if ((a - 0.5) * (b - 0.5) < 0) out.add(Vec2(x + 0.5, y + 0.5 + (0.5 - a) / (b - a)));
    }
  }
  return out;
}

/// 最小二乘直线（主方向），返回 (点, 单位方向, 最大残差)
(Vec2, Vec2, double) fitLine(List<Vec2> pts) {
  final m = pts.fold(Vec2.zero, (s, p) => s + p) * (1 / pts.length);
  var sxx = 0.0, sxy = 0.0, syy = 0.0;
  for (final p in pts) {
    final d = p - m;
    sxx += d.x * d.x;
    sxy += d.x * d.y;
    syy += d.y * d.y;
  }
  final th = 0.5 * math.atan2(2 * sxy, sxx - syy);
  final dir = Vec2(math.cos(th), math.sin(th));
  var worst = 0.0;
  for (final p in pts) {
    final d = p - m;
    worst = math.max(worst, (d.x * dir.y - d.y * dir.x).abs());
  }
  return (m, dir, worst);
}

/// 二次曲线 a x² + b xy + c y² + d x + e y = 1 的最小二乘（以中心附近为原点），返回
/// (中心, 长短轴之比 短 / 长)
(Vec2, double) fitEllipse(List<Vec2> pts, Vec2 origin) {
  final rows = [
    for (final p in pts)
      () {
        final x = p.x - origin.x, y = p.y - origin.y;
        return [x * x, x * y, y * y, x, y];
      }(),
  ];
  final ata = List.generate(5, (_) => Float64List(5));
  final atb = Float64List(5);
  for (final r in rows) {
    for (var i = 0; i < 5; i++) {
      atb[i] += r[i];
      for (var j = 0; j < 5; j++) {
        ata[i][j] += r[i] * r[j];
      }
    }
  }
  // 高斯消元
  for (var col = 0; col < 5; col++) {
    var piv = col;
    for (var r = col + 1; r < 5; r++) {
      if (ata[r][col].abs() > ata[piv][col].abs()) piv = r;
    }
    final t = ata[col];
    ata[col] = ata[piv];
    ata[piv] = t;
    final tb = atb[col];
    atb[col] = atb[piv];
    atb[piv] = tb;
    for (var r = col + 1; r < 5; r++) {
      final f = ata[r][col] / ata[col][col];
      for (var j = col; j < 5; j++) {
        ata[r][j] -= f * ata[col][j];
      }
      atb[r] -= f * atb[col];
    }
  }
  final s = Float64List(5);
  for (var i = 4; i >= 0; i--) {
    var v = atb[i];
    for (var j = i + 1; j < 5; j++) {
      v -= ata[i][j] * s[j];
    }
    s[i] = v / ata[i][i];
  }
  final a = s[0], b = s[1], c = s[2], d = s[3], e = s[4];
  // 中心：∇ = 0
  final det = 4 * a * c - b * b;
  final cx = (b * e - 2 * c * d) / det, cy = (b * d - 2 * a * e) / det;
  // 二次型矩阵的特征值之比 = (短轴 / 长轴)²
  final tr = a + c, dd = math.sqrt((a - c) * (a - c) + b * b);
  final l1 = (tr + dd) / 2, l2 = (tr - dd) / 2;
  return (Vec2(cx + origin.x, cy + origin.y), math.sqrt(l2 / l1));
}

void main() {
  late ShaderRegistry shaders;
  late CoordImages images;
  final full = Platform.environment['E4PIX_FULL_MATRIX'] == '1';
  final configs = full ? allConfigs() : dailyConfigs();

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    images = await CoordImages.create();
  });

  tearDownAll(() => images.dispose());

  Future<DocRenderResult> render(EditDocument doc, DocPurpose p, {NodeId? mask}) =>
      renderAlign(shaders, images.coarse, doc, p, mask: mask);
  Future<RasterComponent> segment(EditDocument doc, DocPurpose p, Vec2 seed, String id) =>
      fakeSegment(shaders, images.coarse, doc, p, seed, id);

  /// 一处与 A、B 都无关的修饰笔画（把右上角的一块挪到左下角）
  final unrelatedRetouch = RetouchStack(
    layers: [
      RetouchLayer(
        id: const NodeId('r_x'),
        strokes: [
          RetouchStroke(
            stroke: Stroke(
              id: const NodeId('s_x'),
              radius: 8,
              hardness: 0.8,
              points: StrokePoints.fromVecs(const [Vec2(30, 130), Vec2(60, 135)]),
            ),
            toolId: 'clone',
            toolVersion: 1,
            data: const OffsetToolData(Vec2(150, -110)),
          ),
        ],
      ),
    ],
  );

  /// 检查覆盖率与「显示的内容属于集合 f」一致（f 为 null 时用 [expected] 逐像素给期望覆盖率）
  Future<void> checkCoverage(
    String what,
    EditDocument doc,
    NodeId local,
    Vec2 Function(int i) shownAt,
    GeometryChain chain, {
    bool Function(double, double)? f,
    double Function(Vec2 s)? expected,
  }) async {
    final r = await render(doc, DocPurpose.maskView, mask: local);
    final cov = await readRgba(r.image);
    final w = r.image.width, h = r.image.height;
    r.dispose();
    // 每个输出像素显示的 C 坐标（没有原像为 null）
    final shown = List<Vec2?>.generate(w * h, (i) {
      final x = i % w, y = i ~/ w;
      return chain.toCanonical(Vec2(x + 0.5, y + 0.5)) == null ? null : shownAt(i);
    });
    // 像素内的线性近似：相邻像素解码坐标的差分（一侧没有原像时用另一侧）
    Vec2 diff(int x, int y, int dx, int dy) {
      final s = shown[y * w + x]!;
      Vec2? at(int u, int v) => (u < 0 || v < 0 || u >= w || v >= h) ? null : shown[v * w + u];
      final p = at(x + dx, y + dy), m = at(x - dx, y - dy);
      if (p != null && m != null) return (p - m) * 0.5;
      if (p != null) return p - s;
      if (m != null) return s - m;
      return Vec2.zero;
    }

    var agree = 0, n = 0;
    var sx = 0.0, sy = 0.0, sw = 0.0, ex = 0.0, ey = 0.0, ew = 0.0, decoy = 0.0;
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final i = y * w + x;
        final s = shown[i];
        if (s == null) continue;
        final c = cov[i * 4 + 3] / 255;
        final double want;
        if (f != null) {
          final m = robust(f, s);
          if (m != null) {
            n++;
            if ((c > 0.5) == m) agree++;
          }
          // 期望覆盖率 = 像素面积里显示 f 内容的比例（4×4 子采样）。只看像素中心的二值在接近轴对齐、
          // 缩放接近 1 的几何下每条边各自按整像素量化，质心偏 0.6 px（枕形）
          final jx = diff(x, y, 1, 0), jy = diff(x, y, 0, 1);
          var inside = 0;
          for (var a = 0; a < 4; a++) {
            for (var b = 0; b < 4; b++) {
              final p = s + jx * ((a + 0.5) / 4 - 0.5) + jy * ((b + 0.5) / 4 - 0.5);
              if (f(p.x, p.y)) inside++;
            }
          }
          want = inside / 16;
        } else {
          want = expected!(s);
          if ((want - 0.5).abs() > 0.25) {
            n++;
            if ((c > 0.5) == (want > 0.5)) agree++;
          }
        }
        sx += c * (x + 0.5);
        sy += c * (y + 0.5);
        sw += c;
        ex += want * (x + 0.5);
        ey += want * (y + 0.5);
        ew += want;
        if (robust(inB, s) == true) decoy = math.max(decoy, c);
      }
    }
    expect(n, greaterThan(20), reason: '$what：可比较的样本太少');
    expect(agree / n, greaterThanOrEqualTo(0.99), reason: '$what：一致率 ${agree / n}');
    expect(sw, greaterThan(0), reason: '$what：没有覆盖');
    final centroidErr = math.sqrt(math.pow(sx / sw - ex / ew, 2) + math.pow(sy / sw - ey / ew, 2));
    expect(centroidErr, lessThanOrEqualTo(0.5), reason: '$what：质心误差 $centroidErr');
    expect(decoy, lessThan(1 / 255), reason: '$what：诱饵 B 上有覆盖 $decoy');
  }

  for (final g1 in configs) {
    test('$g1 → G2', () async {
      final chain1 = GeometryChain.of(kAlignSource, g1.geometry.params);
      final out1 = chain1.outputSize;
      final view = ViewTransform(
        outputSize: ui.Size(out1.width * 1.0, out1.height * 1.0),
        displaySize: ui.Size(out1.width * 2.0, out1.height * 2.0),
      );
      // 用户路径：C 里的内容点 → 显示上的点击位置 → ViewTransform → toCanonical
      Vec2 click(Vec2 content) {
        final d = view.outputToDisplay(chain1.toOutput(content)!);
        return chain1.toCanonical(view.displayToOutput(d))!;
      }

      // ① 画笔：在显示上沿 A 的竖条直线拖动，屏幕半径 10 px
      final d0 = view.outputToDisplay(chain1.toOutput(const Vec2(48, 36))!);
      final d1 = view.outputToDisplay(chain1.toOutput(const Vec2(48, 74))!);
      final brushPts = [
        for (var i = 0; i <= 20; i++) chain1.toCanonical(view.displayToOutput(ui.Offset.lerp(d0, d1, i / 20)!))!,
      ];
      final sim = chain1.similarityAt(brushPts[10])!;
      final radius = 10 / (view.outputLengthToDisplay(1) * sim.scale);
      final brush = BrushComponent(
        id: const NodeId('c_brush'),
        strokes: [
          Stroke(id: const NodeId('s_brush'), radius: radius, hardness: 0.6, points: StrokePoints.fromVecs(brushPts)),
        ],
      );
      // ② 线性渐变：锚点在 A 的左上角、左下角
      final lin = LinearGradientComponent(
        id: const NodeId('c_lin'),
        start: click(const Vec2(40, 30)),
        end: click(const Vec2(40, 80)),
      );
      // ③ 径向渐变：以 A 的中心为中心（C 里的半径、角度）
      final rad = RadialGradientComponent(
        id: const NodeId('c_rad'),
        center: click(const Vec2(52, 50)),
        rx: 18,
        ry: 9,
        rotation: 0.3,
        feather: 0.4,
      );
      // ④ ⑤ SAM / 智能选区：在 A 上点一下；一份文档没有修饰，一份带一笔无关的修饰
      final seed = click(const Vec2(47, 55));
      final docPlain = EditDocument(source: kAlignSource, geometry: g1.geometry);
      final docRetouch = docPlain.copyWith(retouch: unrelatedRetouch);
      final sam = await segment(docPlain, DocPurpose.samGuide, seed, 'c_sam');
      final smart = await segment(docPlain, DocPurpose.smartRegionGuide, seed, 'c_smart');
      final samR = await segment(docRetouch, DocPurpose.samGuide, seed, 'c_samR');
      final smartR = await segment(docRetouch, DocPurpose.smartRegionGuide, seed, 'c_smartR');
      // ⑥ 仿制：把 B 的中心盖到 A 横条上的点击处
      final target = click(const Vec2(66, 38));
      final clone = RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_clone'),
            strokes: [
              RetouchStroke(
                stroke: Stroke(
                  id: const NodeId('s_clone'),
                  radius: 5,
                  hardness: 0.9,
                  points: StrokePoints.fromVecs([target]),
                ),
                toolId: 'clone',
                toolVersion: 1,
                data: OffsetToolData(const Vec2(188, 110) - target),
              ),
            ],
          ),
        ],
      );

      LocalAdjustment local(String id, MaskComponent c) => LocalAdjustment(
        id: NodeId(id),
        components: [c],
        effect: ParamsEffect(LocalParamValues(const {'exposure': 1.0})),
      );
      final locals = [
        local('l_brush', brush),
        local('l_lin', lin),
        local('l_rad', rad),
        local('l_sam', sam),
        local('l_smart', smart),
      ];

      for (final (label, cfg) in [('G1', g1), ('G2', g1.g2)]) {
        final chain = GeometryChain.of(kAlignSource, cfg.geometry.params);
        final doc = EditDocument(source: kAlignSource, geometry: cfg.geometry, locals: locals);
        final docR = EditDocument(
          source: kAlignSource,
          geometry: cfg.geometry,
          retouch: unrelatedRetouch,
          locals: [local('l_samR', samR), local('l_smartR', smartR)],
        );
        final shownAt = await renderShown(shaders, images, EditDocument(source: kAlignSource, geometry: cfg.geometry));
        final where = '$cfg（$label）';

        await checkCoverage(
          '画笔 $where',
          doc,
          const NodeId('l_brush'),
          shownAt,
          chain,
          expected: (s) => tip(distToPolyline(s, brushPts), radius, 0.6),
        );
        for (final (id, d) in [('l_sam', doc), ('l_smart', doc), ('l_samR', docR), ('l_smartR', docR)]) {
          await checkCoverage('$id $where', d, NodeId(id), shownAt, chain, f: inA);
        }

        // 线性渐变：t = 0.5 的等值线是直线，经过锚点前向映射的中点
        {
          final r = await render(doc, DocPurpose.maskView, mask: const NodeId('l_lin'));
          final cov = await readRgba(r.image);
          final pts = isoPoints(cov, r.image.width, r.image.height);
          r.dispose();
          expect(pts.length, greaterThan(10), reason: '线性 $where');
          final (m, dir, resid) = fitLine(pts);
          expect(resid, lessThan(0.5), reason: '线性 $where：直线残差 $resid');
          final mid = (chain.toOutput(lin.start)! + chain.toOutput(lin.end)!) * 0.5;
          final off = mid - m;
          final dist = (off.x * dir.y - off.y * dir.x).abs();
          expect(dist, lessThan(0.5), reason: '线性 $where：中点离等值线 $dist');
        }

        // 径向渐变：长短轴之比 = 存储值，中心在前向映射处
        {
          final r = await render(doc, DocPurpose.maskView, mask: const NodeId('l_rad'));
          final cov = await readRgba(r.image);
          final pts = isoPoints(cov, r.image.width, r.image.height);
          r.dispose();
          final c = chain.toOutput(rad.center)!;
          final (center, ratio) = fitEllipse(pts, c);
          expect(center.distanceTo(c), lessThanOrEqualTo(0.5), reason: '径向 $where：中心');
          expect(
            (ratio - rad.ry / rad.rx).abs() / (rad.ry / rad.rx),
            lessThanOrEqualTo(0.02),
            reason: '径向 $where：轴比 $ratio',
          );
        }

        // 仿制：点击处显示 B 的内容
        {
          final r = await render(
            EditDocument(source: kAlignSource, geometry: cfg.geometry, retouch: clone),
            DocPurpose.viewport,
          );
          final px = await readRgba(r.image);
          final o = chain.toOutput(target)!;
          final i = o.y.floor() * r.image.width + o.x.floor();
          r.dispose();
          final shown = decode(px, i);
          final want = const Vec2(188, 110) + (chain.toCanonical(Vec2(o.x.floor() + 0.5, o.y.floor() + 0.5))! - target);
          expect(shown.distanceTo(want), lessThanOrEqualTo(1.5), reason: '仿制 $where：显示 $shown，应为 $want');
        }
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}
