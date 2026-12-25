import 'dart:math' as math;
import 'dart:ui' show Rect, Size;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show Matrix4;

import 'raster_frame.dart';
import 'similarity.dart';
import 'source_info.dart';
import 'vec.dart';

export 'source_info.dart';

part 'lens_stage.dart';
part 'perspective_stage.dart';
part 'orient_crop_stage.dart';
part 'warp_uniforms.dart';

/// 几何链上的各个空间，按正向顺序排列；第 i 段把空间 i 映射到空间 i + 1
///
/// 阶段 3 时旧管线的实际位置（阶段 5b 之后只剩 C 一个持久化空间）：
/// - [canonical]：解码后的源图（SAM / 智能选区只跑 develop 的 guide 在这里）
/// - [lensCorrected]：镜头校正后，畸变的缩放也乘过了（像素画笔 marks、compose guide 在这里，旧文档叫 S6）
/// - [perspectiveCorrected]：透视校正后
/// - [oriented]：90° 方向 / 拉直 / 翻转之后、裁剪之前（裁剪框的参考空间）
/// - [output]：裁剪后（局部调整的笔画、渐变在这里）
enum GeoSpace { canonical, lensCorrected, perspectiveCorrected, oriented, output }

/// 镜头畸变（只含几何部分；TCA、暗角不改变坐标）
@immutable
final class LensGeometry {
  final double k1, k2, k3, k4, k5;

  /// 光心，归一化
  final double centerX, centerY;

  /// 按多项式校正之后再绕光心缩放的倍数（正数，> 1 是放大）
  final double scale;

  const LensGeometry({
    this.k1 = 0,
    this.k2 = 0,
    this.k3 = 0,
    this.k4 = 0,
    this.k5 = 0,
    this.centerX = 0.5,
    this.centerY = 0.5,
    this.scale = 1,
  }) : assert(scale > 0);

  static const none = LensGeometry();

  bool get isIdentity =>
      k1 == 0 && k2 == 0 && k3 == 0 && k4 == 0 && k5 == 0 && scale == 1;

  @override
  bool operator ==(Object other) =>
      other is LensGeometry &&
      other.k1 == k1 &&
      other.k2 == k2 &&
      other.k3 == k3 &&
      other.k4 == k4 &&
      other.k5 == k5 &&
      other.centerX == centerX &&
      other.centerY == centerY &&
      other.scale == scale;

  @override
  int get hashCode => Object.hash(k1, k2, k3, k4, k5, centerX, centerY, scale);
}

/// 透视：输出单位正方形四角（左上、右上、右下、左下）在输入里的归一化位置
@immutable
final class PerspectiveGeometry {
  final List<Vec2> sourceQuad;

  const PerspectiveGeometry([this.sourceQuad = unitSquare]);

  static const unitSquare = [Vec2(0, 0), Vec2(1, 0), Vec2(1, 1), Vec2(0, 1)];
  static const none = PerspectiveGeometry();

  bool get isIdentity => listEquals(sourceQuad, unitSquare);

  @override
  bool operator ==(Object other) =>
      other is PerspectiveGeometry && listEquals(other.sourceQuad, sourceQuad);

  @override
  int get hashCode => Object.hashAll(sourceQuad);
}

/// 90° 方向 / 拉直 / 翻转
@immutable
final class OrientGeometry {
  /// 0..3：0° / 90° / 180° / 270°（Skia 约定，y 向下时顺时针）
  final int quarterTurns;

  /// 拉直角度（度）
  final double straighten;
  final bool flipH;
  final bool flipV;

  const OrientGeometry({
    this.quarterTurns = 0,
    this.straighten = 0,
    this.flipH = false,
    this.flipV = false,
  });

  static const none = OrientGeometry();

  bool get isIdentity =>
      quarterTurns % 4 == 0 && straighten == 0 && !flipH && !flipV;

  bool get swapsAxes => quarterTurns.isOdd;

  @override
  bool operator ==(Object other) =>
      other is OrientGeometry &&
      other.quarterTurns == quarterTurns &&
      other.straighten == straighten &&
      other.flipH == flipH &&
      other.flipV == flipV;

  @override
  int get hashCode => Object.hash(quarterTurns, straighten, flipH, flipV);
}

/// 裁剪框：oriented 空间里的归一化矩形
@immutable
final class CropBox {
  final double x, y, width, height;

  const CropBox({this.x = 0, this.y = 0, this.width = 1, this.height = 1});

  static const full = CropBox();

  bool get isFull => x == 0 && y == 0 && width == 1 && height == 1;

  @override
  bool operator ==(Object other) =>
      other is CropBox &&
      other.x == x &&
      other.y == y &&
      other.width == width &&
      other.height == height;

  @override
  int get hashCode => Object.hash(x, y, width, height);
}

@immutable
final class GeometryParams {
  final LensGeometry lens;
  final PerspectiveGeometry perspective;
  final OrientGeometry orient;
  final CropBox crop;

  const GeometryParams({
    this.lens = LensGeometry.none,
    this.perspective = PerspectiveGeometry.none,
    this.orient = OrientGeometry.none,
    this.crop = CropBox.full,
  });

  static const identity = GeometryParams();

  bool get isIdentity =>
      lens.isIdentity &&
      perspective.isIdentity &&
      orient.isIdentity &&
      crop.isFull;

  GeometryParams copyWith({
    LensGeometry? lens,
    PerspectiveGeometry? perspective,
    OrientGeometry? orient,
    CropBox? crop,
  }) => GeometryParams(
    lens: lens ?? this.lens,
    perspective: perspective ?? this.perspective,
    orient: orient ?? this.orient,
    crop: crop ?? this.crop,
  );

  @override
  bool operator ==(Object other) =>
      other is GeometryParams &&
      other.lens == lens &&
      other.perspective == perspective &&
      other.orient == orient &&
      other.crop == crop;

  @override
  int get hashCode => Object.hash(lens, perspective, orient, crop);
}

/// 线性部分（例如雅可比）写成 Canvas 矩阵
Matrix4 matrix4FromLinear(Mat2 m) => Matrix4(
  m.a, m.c, 0, 0, //
  m.b, m.d, 0, 0,
  0, 0, 1, 0,
  0, 0, 0, 1,
);

/// 链上的一段：正向、逆向、雅可比都从同一份参数推出
///
/// [fwd] 只在透视段把点送到地平线以外（w ≤ 0）时返回 null；
/// [inv] 落在定义域外（透视 w ≤ 0、镜头折叠区）返回 null
sealed class GeoStage {
  bool get isIdentity;
  Vec2? fwd(Vec2 p);
  Vec2? inv(Vec2 p);

  /// 正向映射在 [p]（本段输入空间）处的雅可比
  Mat2 jac(Vec2 p);
}

/// 唯一的几何描述：镜头 L → 透视 H → 方向 / 拉直 / 翻转 O → 裁剪框 K
///
/// 所有坐标换算、Canvas 矩阵、几何 shader 的 uniform 都只能从这里取。坐标单位是各空间的
/// 像素（像素 i 的中心在 i + 0.5，见 [pixelCenter]）；需要归一化坐标时用 [normToPx] /
/// [pxToNorm]，不要在调用方手写「÷ 宽」。
///
/// （旧管线里镜头、透视、裁剪在渲染分辨率上执行，链按渲染尺寸构建；旧管线已在 5c 收尾时删除）
@immutable
final class GeometryChain {
  final SourceInfo source;
  final GeometryParams params;

  final LensStage lens;
  final PerspectiveStage perspective;
  final OrientStage orient;
  final CropStage crop;

  const GeometryChain._(
    this.source,
    this.params,
    this.lens,
    this.perspective,
    this.orient,
    this.crop,
  );

  /// 唯一的构造入口
  factory GeometryChain.of(SourceInfo src, GeometryParams g) {
    final w = src.width.toDouble(), h = src.height.toDouble();
    final wo = g.orient.swapsAxes ? h : w;
    final ho = g.orient.swapsAxes ? w : h;
    return GeometryChain._(
      src,
      g,
      LensStage(g.lens, w, h),
      PerspectiveStage(g.perspective, w, h),
      OrientStage(g.orient, w, h),
      CropStage(g.crop, wo, ho),
    );
  }

  /// 分段访问，只给测试和调试用；第 i 段把 [GeoSpace] i 映射到 i + 1
  List<GeoStage> get stages => [lens, perspective, orient, crop];

  /// L0 输出尺寸（唯一的取整规则，见 [CropStage]）
  Size2i get outputSize => crop.outputSize;

  /// 裁剪前的 oriented 尺寸（裁剪编辑模式用）
  Size2i get orientedSize => params.orient.swapsAxes
      ? Size2i(source.height, source.width)
      : Size2i(source.width, source.height);

  /// 几何指纹（缓存键用）。只含网格尺寸和参数：方向约定、解码器（去马赛克质量）不影响几何
  int get fp => Object.hash(source.width, source.height, params);

  /// 同一个网格尺寸和同一份参数构建的链相等（各段都由它们推出）
  @override
  bool operator ==(Object other) =>
      other is GeometryChain &&
      other.source.sameGrid(source) &&
      other.params == params;

  @override
  int get hashCode => fp;

  /// 某个空间的像素尺寸
  Size sizeOf(GeoSpace s) => switch (s) {
    GeoSpace.canonical ||
    GeoSpace.lensCorrected ||
    GeoSpace.perspectiveCorrected => Size(
      source.width.toDouble(),
      source.height.toDouble(),
    ),
    GeoSpace.oriented => Size(
      orientedSize.width.toDouble(),
      orientedSize.height.toDouble(),
    ),
    GeoSpace.output => Size(
      outputSize.width.toDouble(),
      outputSize.height.toDouble(),
    ),
  };

  /// 覆盖整个空间 [s] 的 [w]×[h] 位图（代理图、guide、蒙版纹理等）
  RasterFrame frameOf(GeoSpace s, int w, int h) {
    final sz = sizeOf(s);
    return RasterFrame.covering(sz.width, sz.height, w, h);
  }

  /// 归一化坐标（相对空间 [s] 的宽、高）→ 像素坐标
  Vec2 normToPx(GeoSpace s, Vec2 n) {
    final sz = sizeOf(s);
    return Vec2(n.x * sz.width, n.y * sz.height);
  }

  /// 像素坐标 → 归一化坐标（相对空间 [s] 的宽、高）
  Vec2 pxToNorm(GeoSpace s, Vec2 p) {
    final sz = sizeOf(s);
    return Vec2(p.x / sz.width, p.y / sz.height);
  }

  // ── 点映射 ──

  /// 空间 [from] 的点映射到空间 [to]；正向或逆向都可以。落在定义域外返回 null
  Vec2? map(Vec2 p, {required GeoSpace from, required GeoSpace to}) {
    final st = stages;
    Vec2? q = p;
    if (from.index <= to.index) {
      for (var i = from.index; i < to.index && q != null; i++) {
        q = st[i].fwd(q);
      }
    } else {
      for (var i = from.index - 1; i >= to.index && q != null; i--) {
        q = st[i].inv(q);
      }
    }
    return q;
  }

  /// [map] 的归一化版本：两端都是各自空间的归一化坐标
  Vec2? mapNorm(Vec2 n, {required GeoSpace from, required GeoSpace to}) {
    final q = map(normToPx(from, n), from: from, to: to);
    return q == null ? null : pxToNorm(to, q);
  }

  /// C → 输出，闭式
  Vec2? toOutput(Vec2 c) =>
      map(c, from: GeoSpace.canonical, to: GeoSpace.output);

  /// 输出 → C；落在定义域外（透视 w ≤ 0、镜头折叠区）返回 null
  Vec2? toCanonical(Vec2 o) =>
      map(o, from: GeoSpace.output, to: GeoSpace.canonical);

  /// C → 裁剪前的 oriented 空间（裁剪编辑 UI）
  Vec2? toOriented(Vec2 c) =>
      map(c, from: GeoSpace.canonical, to: GeoSpace.oriented);

  Vec2? orientedToCanonical(Vec2 p) =>
      map(p, from: GeoSpace.oriented, to: GeoSpace.canonical);

  // ── 局部线性化 ──

  /// ∂to/∂from 在 [p]（空间 [from]）处的值，各段解析雅可比按链式法则相乘。只支持正向
  Mat2? jacobian(
    Vec2 p, {
    GeoSpace from = GeoSpace.canonical,
    GeoSpace to = GeoSpace.output,
  }) {
    assert(from.index <= to.index);
    final st = stages;
    var j = Mat2.identity;
    Vec2? q = p;
    for (var i = from.index; i < to.index; i++) {
      if (q == null) return null;
      j = st[i].jac(q) * j;
      q = st[i].fwd(q);
    }
    return q == null ? null : j;
  }

  /// 雅可比的极分解：s = √|det J|，Q = 最近的正交矩阵（可能含镜像）
  Similarity? similarityAt(
    Vec2 p, {
    GeoSpace from = GeoSpace.canonical,
    GeoSpace to = GeoSpace.output,
  }) {
    final j = jacobian(p, from: from, to: to);
    return j == null ? null : Similarity.fromJacobian(j);
  }

  // ── 区域（保守外包，用于 tile 依赖和脏区域）──

  /// [r]（空间 [from]）映射到空间 [to] 后的外包矩形，外扩 [pad] 像素。
  /// 沿边界采样 + 内部网格；全部落在定义域外时返回 null
  Rect? boundsOf(
    Rect r, {
    required GeoSpace from,
    required GeoSpace to,
    double pad = 0,
  }) {
    const n = 32;
    var minX = double.infinity, minY = double.infinity;
    var maxX = double.negativeInfinity, maxY = double.negativeInfinity;
    for (var i = 0; i <= n; i++) {
      for (var j = 0; j <= n; j++) {
        if (i != 0 && i != n && j != 0 && j != n && (i + j).isOdd) continue;
        final p = Vec2(
          r.left + r.width * i / n,
          r.top + r.height * j / n,
        );
        final q = map(p, from: from, to: to);
        if (q == null || !q.isFinite) continue;
        minX = math.min(minX, q.x);
        minY = math.min(minY, q.y);
        maxX = math.max(maxX, q.x);
        maxY = math.max(maxY, q.y);
      }
    }
    if (!minX.isFinite) return null;
    // 采样间隔里的弯曲：按边长的 1 / n 再外扩一点
    final slack = math.max(maxX - minX, maxY - minY) / n;
    return Rect.fromLTRB(
      minX - pad - slack,
      minY - pad - slack,
      maxX + pad + slack,
      maxY + pad + slack,
    );
  }

  Rect? canonicalBoundsOf(Rect outputRect, {double pad = 0}) => boundsOf(
    outputRect,
    from: GeoSpace.output,
    to: GeoSpace.canonical,
    pad: pad,
  );

  Rect? outputBoundsOf(Rect canonicalRect, {double pad = 0}) => boundsOf(
    canonicalRect,
    from: GeoSpace.canonical,
    to: GeoSpace.output,
    pad: pad,
  );

  /// 输出 LOD k 时整层统一使用的规范 LOD（避免 tile 间锐度接缝）
  ///
  /// 取全图最大的局部放大倍数 s（输出像素 / C 像素），m = ⌊k − log₂ s⌋。放大不到 [lodSlack] 倍的不为它多读
  /// 一层：镜头校正总有一处放大一点，而多读一层，规范空间里要算的像素是四倍
  int canonicalLodFor(int outputLod) {
    var sMax = 0.0;
    const n = 4;
    for (var i = 0; i <= n; i++) {
      for (var j = 0; j <= n; j++) {
        final p = Vec2(source.width * i / n, source.height * j / n);
        final s = similarityAt(p)?.scale;
        if (s != null && s.isFinite) sMax = math.max(sMax, s);
      }
    }
    if (sMax <= 0) return outputLod;
    if (sMax > 1) sMax = math.max(1, sMax / lodSlack);
    return math.max(0, (outputLod - math.log(sMax) / math.ln2).floor());
  }

  /// 见 [canonicalLodFor]：四分之一层
  static final double lodSlack = math.pow(2, 0.25).toDouble();

  /// 几何需要插值：镜头、透视或拉直（90° 的整数倍和翻转在像素中心之间一一对应，整数裁剪框平移也是）
  bool get resamples =>
      !lens.isIdentity || !perspective.isIdentity || params.orient.straighten != 0;

  /// geometry_warp 在输出 LOD k 时读规范空间的哪一层：[canonicalLodFor]，几何需要插值时再细一层。
  ///
  /// 在粗一层上双线性插值，相当于在盒式降采样之外又叠了一个 2^m 宽的三角滤波，跨 LOD 的结果比
  /// 「L0 渲染再盒式降采样」软：拉直 3° 的文档在 LOD 3 下 ΔE00 均值 1.12（超过 §3.5.10 的 1.0），
  /// 细一层后 0.43。代价是这类文档的规范空间工作量 ×4（输出空间的节点不变）
  int warpSourceLodFor(int outputLod) {
    final m = canonicalLodFor(outputLod);
    return resamples ? math.max(0, m - 1) : m;
  }

  // ── 逐像素映射（CPU 采样用）──

  /// 把 [from] 空间里位图 [frame] 的每个像素中心映射到 [to] 空间，对能映射的像素调用
  /// [visit]`(i, j, x, y)`；落在定义域外的像素不调用
  ///
  /// 区间内没有镜头段时是射影变换，直接用 3×3 矩阵；含镜头时在 [cell] 像素的网格节点上
  /// 精确求值、格内双线性插值（镜头映射光滑，16 px 的格子误差约 0.01 px），
  /// 节点有定义域外的格子逐像素精确求值
  void forEachPixelCenter(
    RasterFrame frame, {
    required GeoSpace from,
    required GeoSpace to,
    required void Function(int i, int j, double x, double y) visit,
    int cell = 16,
  }) {
    final lo = math.min(from.index, to.index), hi = math.max(from.index, to.index);
    final hasLens = lo == 0 && hi > 0 && !lens.isIdentity;
    if (!hasLens) {
      // 射影：正向矩阵；逆向用伴随矩阵（只差一个比例）
      var m = Mat3.diag(1, 1, 1);
      for (var k = math.max(lo, 1); k < hi; k++) {
        m = _stageMatrix(stages[k]) * m;
      }
      if (from.index > to.index) m = m.adjugate();
      // 让输入中心处 w > 0
      final cx = frame.extent.center.dx, cy = frame.extent.center.dy;
      if (m[6] * cx + m[7] * cy + m[8] < 0) m = m.scaled(-1);
      for (var j = 0; j < frame.height; j++) {
        final y = frame.centerY(j);
        for (var i = 0; i < frame.width; i++) {
          final x = frame.centerX(i);
          final w = m[6] * x + m[7] * y + m[8];
          if (w <= 0) continue;
          visit(
            i,
            j,
            (m[0] * x + m[1] * y + m[2]) / w,
            (m[3] * x + m[4] * y + m[5]) / w,
          );
        }
      }
      return;
    }

    final nx = (frame.width - 1) ~/ cell + 2, ny = (frame.height - 1) ~/ cell + 2;
    final gx = Float64List(nx * ny), gy = Float64List(nx * ny);
    final ok = List<bool>.filled(nx * ny, false);
    int nodeI(int a) => math.min(a * cell, frame.width - 1);
    int nodeJ(int b) => math.min(b * cell, frame.height - 1);
    for (var b = 0; b < ny; b++) {
      for (var a = 0; a < nx; a++) {
        final q = map(
          Vec2(frame.centerX(nodeI(a)), frame.centerY(nodeJ(b))),
          from: from,
          to: to,
        );
        if (q == null || !q.isFinite) continue;
        gx[b * nx + a] = q.x;
        gy[b * nx + a] = q.y;
        ok[b * nx + a] = true;
      }
    }
    for (var j = 0; j < frame.height; j++) {
      final b = math.min(j ~/ cell, ny - 2);
      final j0 = nodeJ(b), j1 = nodeJ(b + 1);
      final ty = j1 == j0 ? 0.0 : (j - j0) / (j1 - j0);
      for (var i = 0; i < frame.width; i++) {
        final a = math.min(i ~/ cell, nx - 2);
        final k00 = b * nx + a, k10 = k00 + 1, k01 = k00 + nx, k11 = k01 + 1;
        if (ok[k00] && ok[k10] && ok[k01] && ok[k11]) {
          final i0 = nodeI(a), i1 = nodeI(a + 1);
          final tx = i1 == i0 ? 0.0 : (i - i0) / (i1 - i0);
          final top = gx[k00] + (gx[k10] - gx[k00]) * tx;
          final bot = gx[k01] + (gx[k11] - gx[k01]) * tx;
          final topY = gy[k00] + (gy[k10] - gy[k00]) * tx;
          final botY = gy[k01] + (gy[k11] - gy[k01]) * tx;
          visit(i, j, top + (bot - top) * ty, topY + (botY - topY) * ty);
        } else {
          final q = map(
            Vec2(frame.centerX(i), frame.centerY(j)),
            from: from,
            to: to,
          );
          if (q != null && q.isFinite) visit(i, j, q.x, q.y);
        }
      }
    }
  }

  /// 射影段的正向齐次矩阵（镜头段不是射影变换，不能调用）
  static Mat3 _stageMatrix(GeoStage st) => switch (st) {
    LensStage() => throw StateError('镜头段不是射影变换'),
    PerspectiveStage p => p.isIdentity ? Mat3.diag(1, 1, 1) : p.forwardMatrix,
    OrientStage o => Mat3(
      Float64List.fromList([
        o.linear.a,
        o.linear.b,
        o.outCenter.x - o.linear.transform(o.inCenter).x,
        o.linear.c,
        o.linear.d,
        o.outCenter.y - o.linear.transform(o.inCenter).y,
        0,
        0,
        1,
      ]),
    ),
    CropStage c => Mat3(
      Float64List.fromList([1, 0, -c.offset.x, 0, 1, -c.offset.y, 0, 0, 1]),
    ),
  };

  // ── 给 Canvas / shader ──

  /// [from] → [to] 的正向映射写成 Canvas 矩阵（透视用齐次矩阵）。
  /// 区间内有非恒等的镜头段时返回 null（镜头不是射影变换）
  Matrix4? canvasMatrix({required GeoSpace from, required GeoSpace to}) {
    assert(from.index <= to.index);
    var m = Mat3.diag(1, 1, 1);
    for (var i = from.index; i < to.index; i++) {
      final st = stages[i];
      if (st is LensStage) {
        if (!st.isIdentity) return null;
        continue;
      }
      m = _stageMatrix(st) * m;
    }
    final v = m.m;
    return Matrix4(
      v[0], v[3], 0, v[6], //
      v[1], v[4], 0, v[7],
      0, 0, 1, 0,
      v[2], v[5], 0, v[8],
    );
  }

  /// 透视段的逆单应（输出 uv → 输入 uv，GLSL mat3 列主序；旧管线 perspective.frag 的 uniform 格式，
  /// 现在测试用它比较单应）
  Float32List perspectiveShaderMatrix() => perspective.shaderMatrix();
}
