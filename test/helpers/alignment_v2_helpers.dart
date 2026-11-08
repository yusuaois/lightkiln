// 新管线的对齐测试共用：坐标编码源图、物体 A / 诱饵 B、假分割器
import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/persistence/asset_store.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';

const int kAlignW = 240, kAlignH = 160;
const kAlignSource = SourceInfo(kAlignW, kAlignH);

/// A：偏心的 L 形
bool inA(double x, double y) => (x >= 40 && x < 80 && y >= 30 && y < 46) || (x >= 40 && x < 56 && y >= 30 && y < 80);

/// B：A 关于中心的对称位置附近的方块（形状与 A 不同）
bool inB(double x, double y) => x >= 178 && x < 198 && y >= 100 && y < 120;

/// 离边界 ≥ 2 px 时的归属，太靠近边界返回 null
bool? robust(bool Function(double, double) f, Vec2 s) {
  var any = false, all = true;
  for (final dx in [-2.0, 0.0, 2.0]) {
    for (final dy in [-2.0, 0.0, 2.0]) {
      final v = f(s.x + dx, s.y + dy);
      any = any || v;
      all = all && v;
    }
  }
  return all ? true : (any ? null : false);
}

/// R、G 编码像素自身坐标的源图（B = 128）
Future<ui.Image> coordinateSource() {
  final px = Uint8List(kAlignW * kAlignH * 4);
  for (var y = 0; y < kAlignH; y++) {
    for (var x = 0; x < kAlignW; x++) {
      final i = (y * kAlignW + x) * 4;
      px[i] = x;
      px[i + 1] = y;
      px[i + 2] = 128;
      px[i + 3] = 255;
    }
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, kAlignW, kAlignH, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

/// 细坐标的三角波：周期 [_kFinePeriod] 像素，斜率 ±[_kFineSlope] / 像素，值在 0..240
const int _kFinePeriod = 32, _kFineSlope = 15, _kFinePeak = _kFineSlope * _kFinePeriod ~/ 2;

/// 第二张细坐标图的相位（1/4 周期）：两张图的折点相距 8 px
const int _kFineShift = _kFinePeriod ~/ 4;

int _fineValue(int i) {
  final t = i % _kFinePeriod;
  return _kFineSlope * (t <= _kFinePeriod ~/ 2 ? t : _kFinePeriod - t);
}

/// 细坐标源图：R、G 是坐标的三角波（像素中心之间线性，双线性插值后仍精确），B = 128。
/// 8 位的 [coordinateSource] 只有整像素精度，几何接近轴对齐、缩放接近 1 时量化误差在一个物体的
/// 两端各自相关、不能抵消（对齐矩阵的质心判据是 0.5 px）。三角波在折点两侧的值对称，粗坐标
/// （±0.5 px）分不清在哪一侧，所以另渲染一张相位错开 1/4 周期的（[shifted]），[decodeFine] 每个轴
/// 取离折点远的那张，解出 ~1/15 px
Future<ui.Image> fineCoordinateSource({bool shifted = false}) {
  final s = shifted ? _kFineShift : 0;
  final px = Uint8List(kAlignW * kAlignH * 4);
  for (var y = 0; y < kAlignH; y++) {
    for (var x = 0; x < kAlignW; x++) {
      final i = (y * kAlignW + x) * 4;
      px[i] = _fineValue(x + s);
      px[i + 1] = _fineValue(y + s);
      px[i + 2] = 128;
      px[i + 3] = 255;
    }
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, kAlignW, kAlignH, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

/// 用粗坐标（±0.5 px）在三角波（相位 [shift]）的候选解里选最近的一个
double _refine(double coarse, int fine, int shift) {
  final w = coarse - 0.5 + shift; // 三角波自变量（像素索引单位）
  final f = fine / _kFineSlope;
  final n0 = (w / _kFinePeriod).floor() - 1;
  var best = w, bestD = double.infinity;
  for (var n = n0; n <= n0 + 2; n++) {
    for (final c in [n * _kFinePeriod + f, (n + 1) * _kFinePeriod - f]) {
      final d = (c - w).abs();
      if (d < bestD) {
        bestD = d;
        best = c;
      }
    }
  }
  // 粗坐标的误差 ≤ 0.5，离它超过 1 px 的解说明这里不是线性区（钳边、混合），退回粗坐标
  return bestD <= 1 ? best - shift + 0.5 : coarse;
}

double _refineAxis(double coarse, int a, int b) {
  int margin(int v) => v < _kFinePeak - v ? v : _kFinePeak - v;
  return margin(a) >= margin(b) ? _refine(coarse, a, 0) : _refine(coarse, b, _kFineShift);
}

/// 坐标图的亚像素解码。三张图同一几何渲染：[coarse] 来自 [coordinateSource]，[fine] /
/// [fineShifted] 来自 [fineCoordinateSource]（`shifted: false / true`）
Vec2 decodeFine(Uint8List coarse, Uint8List fine, Uint8List fineShifted, int i) {
  final c = decode(coarse, i);
  return Vec2(
    _refineAxis(c.x, fine[i * 4], fineShifted[i * 4]),
    _refineAxis(c.y, fine[i * 4 + 1], fineShifted[i * 4 + 1]),
  );
}

/// 解码坐标用的三张源图（[coordinateSource]、[fineCoordinateSource] 的两种相位）
final class CoordImages {
  final ui.Image coarse, fine, fineShifted;
  const CoordImages._(this.coarse, this.fine, this.fineShifted);

  static Future<CoordImages> create() async =>
      CoordImages._(await coordinateSource(), await fineCoordinateSource(), await fineCoordinateSource(shifted: true));

  void dispose() {
    coarse.dispose();
    fine.dispose();
    fineShifted.dispose();
  }
}

/// [doc] 用 viewport（输出 LOD 0）渲染三张坐标图，返回「输出像素 i 显示的 C 坐标」（亚像素）
Future<Vec2 Function(int i)> renderShown(ShaderRegistry shaders, CoordImages images, EditDocument doc) async {
  Future<Uint8List> one(ui.Image src) async {
    final r = await renderAlign(shaders, src, doc, DocPurpose.viewport);
    try {
      return await readRgba(r.image);
    } finally {
      r.dispose();
    }
  }

  final a = await one(images.coarse), b = await one(images.fine), c = await one(images.fineShifted);
  return (i) => decodeFine(a, b, c, i);
}

Future<Uint8List> readRgba(ui.Image img) async {
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// 坐标图解码：像素显示的 C 坐标（双线性下解码值 + 0.5）
Vec2 decode(Uint8List px, int i) => Vec2(px[i * 4] + 0.5, px[i * 4 + 1] + 0.5);

Future<DocRenderResult> renderAlign(
  ShaderRegistry shaders,
  ui.Image coords,
  EditDocument doc,
  DocPurpose p, {
  NodeId? mask,
}) => DocRenderExecutor(shaders).render(
  DocRenderRequest(
    document: doc,
    purpose: p,
    source: CanonicalSource(coords, kAlignSource),
    outputLod: p.spec.lod is OutLodByCaller ? 0 : null,
    maskLocal: mask,
  ),
);

/// 确定性的假分割器：在 [p]（samGuide / smartRegionGuide）的 guide 上，种子所在的、内容属于 A 的
/// 4 连通区域 → 栅格组件（frame = guide 的 frame，不经过任何裁剪数学）
Future<RasterComponent> fakeSegment(
  ShaderRegistry shaders,
  ui.Image coords,
  EditDocument doc,
  DocPurpose p,
  Vec2 seedC,
  String id,
) async {
  final g = await renderAlign(shaders, coords, doc, p);
  final frame = g.canonicalFrame!;
  final px = await readRgba(g.image);
  g.dispose();
  final w = frame.width, h = frame.height;
  final mask = Uint8List(w * h);
  final seed = frame.pixelAt(seedC)!;
  final queue = Queue<(int, int)>()..add(seed);
  while (queue.isNotEmpty) {
    final (x, y) = queue.removeFirst();
    if (x < 0 || y < 0 || x >= w || y >= h) continue;
    final i = y * w + x;
    if (mask[i] != 0) continue;
    final s = decode(px, i);
    if (!inA(s.x, s.y)) continue;
    mask[i] = 255;
    queue
      ..add((x + 1, y))
      ..add((x - 1, y))
      ..add((x, y + 1))
      ..add((x, y - 1));
  }
  final a = MaskAsset(mask, w, h);
  return RasterComponent(
    id: NodeId(id),
    asset: AssetRef(a.id, w, h, mask),
    frame: frame,
    provenance: RasterProvenance(
      producer: 'test',
      seeds: [(seedC.x, seedC.y, 1)],
      guideTap: 'retouched',
      guideMaxEdge: math.max(w, h),
    ),
  );
}
