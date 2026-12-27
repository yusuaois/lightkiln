// 新管线（阶段 5b）测试共用：合成源图和 v2 文档。每种节点至少出现在一份文档里
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'dart:ui' show Rect;

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/grain_params.dart';
import 'package:e4pix/core/models/hsl_bands.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/models/perspective_params.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/persistence/asset_store.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/passes.dart';
import 'package:e4pix/render/source_pixels.dart';
import 'package:e4pix/render/source_pyramid.dart';

import 'render_helpers.dart';
import 'wide_samples.dart';

/// 环境变量 `E4PIX_WIDE`：这里造的源图和样例文档都换成宽照片，编码值乘上它（大于 1 时有比白更亮的内容）；同一套测试在
/// 宽照片上再跑一遍
final double? kWideGain = double.tryParse(Platform.environment['E4PIX_WIDE'] ?? '');

/// 「像照片的」合成源图：平滑的颜色渐变 + 带限的值噪声（格子 6–24 px，没有亚像素的细线）+ 几个软边色块。
/// 跨 LOD 的一致性（§3.1.6 ③）要在这种统计上量：1 px 的细线、棋盘格在任何重采样下都会混叠。
/// [sensorNoise] > 0 时每个像素再加独立的噪声（标准差约 [sensorNoise]，像 RAW 的预览），
/// 降噪的跨 LOD 统计要在它上面量
Future<ui.Image> photoLikeSource(int w, int h, {int seed = 3, double sensorNoise = 0}) {
  final rnd = math.Random(seed);
  final noiseRnd = math.Random(seed + 1);
  double gauss() {
    // 12 个均匀分布之和 − 6 ≈ N(0, 1)
    var t = 0.0;
    for (var i = 0; i < 12; i++) {
      t += noiseRnd.nextDouble();
    }
    return t - 6;
  }

  List<Float64List> lattice(int cell) {
    final gw = w ~/ cell + 2, gh = h ~/ cell + 2;
    return [for (var c = 0; c < 3; c++) Float64List.fromList([for (var i = 0; i < gw * gh; i++) rnd.nextDouble() - 0.5])];
  }

  double smooth(double t) => t * t * (3 - 2 * t);
  final octaves = [(24, 60.0, lattice(24)), (12, 40.0, lattice(12)), (6, 22.0, lattice(6))];
  final blobs = [
    for (var i = 0; i < 6; i++)
      (rnd.nextDouble() * w, rnd.nextDouble() * h, 30 + rnd.nextDouble() * 80, [
        for (var c = 0; c < 3; c++) rnd.nextDouble() * 255,
      ]),
  ];
  final px = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final o = (y * w + x) * 4;
      final base = [40 + 170.0 * x / w, 30 + 190.0 * y / h, 200 - 150.0 * (x + y) / (w + h)];
      for (final (cell, amp, lat) in octaves) {
        final gw = w ~/ cell + 2;
        final fx = x / cell, fy = y / cell;
        final ix = fx.floor(), iy = fy.floor();
        final tx = smooth(fx - ix), ty = smooth(fy - iy);
        for (var c = 0; c < 3; c++) {
          final l = lat[c];
          final a = l[iy * gw + ix], b = l[iy * gw + ix + 1];
          final cc = l[(iy + 1) * gw + ix], d = l[(iy + 1) * gw + ix + 1];
          base[c] += amp * ((a + (b - a) * tx) * (1 - ty) + (cc + (d - cc) * tx) * ty);
        }
      }
      for (final (bx, by, r, col) in blobs) {
        final dd = math.sqrt((x - bx) * (x - bx) + (y - by) * (y - by));
        final t = 1 - smooth(((dd - r * 0.7) / (r * 0.3)).clamp(0.0, 1.0));
        for (var c = 0; c < 3; c++) {
          base[c] += (col[c] - base[c]) * t * 0.8;
        }
      }
      for (var c = 0; c < 3; c++) {
        final n = sensorNoise > 0 ? sensorNoise * gauss() : 0.0;
        px[o + c] = (base[c] + n).round().clamp(0, 255);
      }
      px[o + 3] = 255;
    }
  }
  if (kWideGain case final gain?) return _wideShown(widened(px, w, h, gain: gain), w, h);
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, w, h, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

/// [image]（[photoLikeSource] 造的）的全尺寸像素，拷一份
Future<SourcePixels> sourcePixelsOf(ui.Image image) async {
  final own = SourcePixels.of(image);
  if (own != null) return SourcePixels.copyOf(own.bytes, own.width, own.height, wide: own.wide);
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return SourcePixels.copyOf(data!.buffer.asUint8List(), image.width, image.height);
}

/// 像打开着的 RAW：[image]（[photoLikeSource] 造的）的金字塔第 [level] 层，全尺寸的像素挂在它上面
Future<ui.Image> rawShownOf(ShaderRegistry shaders, ui.Image image, {int level = 1}) async {
  final pixels = await sourcePixelsOf(image);
  if (pixels.wide) return wideShown(shaders, pixels.bytes, pixels.width, pixels.height, level: level);
  final shown = await pyramidLevelFromPixels(shaders, pixels, level);
  SourcePixels.attach(shown, pixels);
  return shown;
}

/// 照 [px]（RGBA）造的源图。宽照片上跑时编码值不变
Future<ui.Image> sourceImageOf(Uint8List px, int w, int h) {
  if (kWideGain != null) return _wideShown(widened(px, w, h), w, h);
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

/// 执行器交出的 [image]（[width] 个像素宽）的像素。宽图收成 8 位再读
Future<Uint8List> resultBytes(ShaderRegistry shaders, ui.Image image, int width) async {
  final shown = isWide(image, width) ? await narrowImage(shaders, image) : image;
  final data = await shown.toByteData(format: ui.ImageByteFormat.rawRgba);
  if (shown != image) shown.dispose();
  return data!.buffer.asUint8List();
}

Future<ui.Image> _wideShown(Uint8List bytes, int w, int h) async => wideShown(await loadShaderRegistry(), bytes, w, h);

SourceInfo sourceOf(int w, int h) => kWideGain != null ? wideSourceOf(w, h) : SourceInfo(
  w,
  h,
  orientation: const SourceOrientation.libraw(0),
  decoder: const SourceDecoder.libraw('0.22.0', Demosaic.ahd),
);

Stroke strokeOf(String id, List<Vec2> pts, {double radius = 30, double hardness = 0.6, double flow = 1, double opacity = 1, StrokeMode mode = StrokeMode.paint}) =>
    Stroke(
      id: NodeId(id),
      mode: mode,
      radius: radius,
      hardness: hardness,
      flow: flow,
      opacity: opacity,
      points: StrokePoints.fromVecs(pts),
    );

LocalAdjustment localOf(String id, List<MaskComponent> comps, Map<String, double> params, {double amount = 1, bool invert = false}) =>
    LocalAdjustment(
      id: NodeId(id),
      amount: amount,
      invert: invert,
      components: comps,
      effect: ParamsEffect(LocalParamValues(params)),
    );

/// 左半边选中的栅格组件（覆盖整幅源图）
RasterComponent halfRaster(String id, SourceInfo src, {int w = 64, int h = 48}) {
  final px = Uint8List(w * h);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w ~/ 2; x++) {
      px[y * w + x] = 255;
    }
  }
  final a = MaskAsset(px, w, h);
  return RasterComponent(
    id: NodeId(id),
    asset: AssetRef(a.id, w, h, px),
    frame: RasterFrame(Rect.fromLTWH(0, 0, src.width.toDouble(), src.height.toDouble()), w, h),
  );
}

/// 带恢复历史画面的样例文档（宽 [w]、高 [h]）：
/// - `restore`：几何不是恒等（旋转、拉直、裁剪）；快照的调色、降噪、修饰层、局部调整都与当前文档不同；恢复历史
///   画面排在两个参数局部调整中间，蒙版是画笔减去一条线性渐变；当前文档带锐化；
/// - `nested`：两层嵌套——当前文档恢复 `h_r2`，它里面的恢复历史画面引用更早的 `h_r1`，`h_r1` 里的又引用最早的
///   `h_r0`；另有一个局部调整直接引用 `h_r1`（同一个快照两处用）。几何带透视
Map<String, EditDocument> historyRestoreDocs(int w, int h) {
  final src = sourceOf(w, h);
  final cx = w / 2, cy = h / 2;
  BrushComponent brush(String id, List<Vec2> pts, {double radius = 50, double hardness = 0.6}) => BrushComponent(
    id: NodeId(id),
    strokes: [strokeOf('s_$id', pts, radius: radius, hardness: hardness)],
  );
  LocalAdjustment restore(String id, String snapshot, List<MaskComponent> comps, {double amount = 1}) =>
      LocalAdjustment(id: NodeId(id), amount: amount, components: comps, effect: HistoryRestoreEffect(NodeId(snapshot)));
  HistorySnapshot snap(int day, DevelopParams develop, {RetouchStack retouch = RetouchStack.empty, List<LocalAdjustment> locals = const []}) =>
      HistorySnapshot(
        label: 'd$day',
        at: DateTime.utc(2026, 11, day),
        fromRevision: day,
        develop: develop,
        retouch: retouch,
        locals: locals,
      );
  final cloned = EditDocument(source: src)
      .appendRetouchStroke(
        RetouchStroke(
          stroke: strokeOf('s_hr_clone', [Vec2(cx - 80, cy - 40), Vec2(cx + 10, cy - 10)], radius: 30, hardness: 0.7),
          toolId: 'clone',
          toolVersion: 1,
          data: OffsetToolData(Vec2(cx * 0.4, cy * 0.2)),
        ),
        newLayerId: const NodeId('r_hr'),
      )
      .retouch;
  final r0 = snap(1, const DevelopParams(exposure: -1.2, saturation: -40));
  final r1 = snap(
    2,
    const DevelopParams(exposure: 0.9, contrast: 20, denoiseLuma: 40, sharpenAmount: 50),
    retouch: cloned,
    locals: [
      localOf('l_r1_own', [brush('c_r1_own', [Vec2(cx - 160, cy + 40), Vec2(cx + 150, cy + 10)])], {'exposure': -1.0}),
      restore('l_r1_n', 'h_r0', [brush('c_r1_n', [Vec2(cx + 40, cy - 110), Vec2(cx + 120, cy + 90)], radius: 45)]),
    ],
  );
  final r2 = snap(
    3,
    const DevelopParams(temperature: 7500, shadows: 30),
    locals: [
      restore('l_r2_n', 'h_r1', [brush('c_r2_n', [Vec2(cx - 120, cy - 60), Vec2(cx + 160, cy + 60)], radius: 70)]),
      localOf('l_r2_own', [brush('c_r2_own', [Vec2(cx - 200, cy), Vec2(cx - 60, cy + 90)], radius: 35)], {'saturation': 40}),
    ],
  );
  final own = localOf('l_hr_a', [brush('c_hr_a', [Vec2(cx - 220, cy - 100), Vec2(cx - 20, cy - 70)], radius: 45)], {'exposure': 0.8});
  final after = localOf('l_hr_c', [brush('c_hr_c', [Vec2(cx + 20, cy + 20), Vec2(cx + 200, cy + 100)], radius: 40)], {'contrast': 40});
  return {
    'restore': EditDocument(
      source: src,
      develop: const DevelopParams(exposure: -0.3, saturation: 20, sharpenAmount: 40),
      geometry: const DocumentGeometry(
        orient: OrientGeometry(quarterTurns: 1, straighten: 3),
        crop: CropBox(x: 0.1037, y: 0.0731, width: 0.8, height: 0.82),
      ),
      locals: [
        own,
        restore('l_hr', 'h_r1', [
          brush('c_hr', [Vec2(cx - 150, cy - 30), Vec2(cx + 30, cy + 50), Vec2(cx + 170, cy - 20)], radius: 60),
          LinearGradientComponent(
            id: const NodeId('c_hr_g'),
            op: MaskOp.subtract,
            start: Vec2(cx + 60, cy),
            end: Vec2(cx + 200, cy + 40),
          ),
        ]),
        after,
      ],
      snapshots: {const NodeId('h_r0'): r0, const NodeId('h_r1'): r1},
    ),
    'nested': EditDocument(
      source: src,
      develop: const DevelopParams(exposure: 0.2, contrast: 10),
      geometry: const DocumentGeometry(perspective: PerspectiveParams(topLeftX: 0.06, topRightX: -0.06)),
      locals: [
        restore('l_hn', 'h_r2', [brush('c_hn', [Vec2(cx - 180, cy - 20), Vec2(cx + 180, cy + 30)], radius: 90)]),
        own,
        restore('l_hn1', 'h_r1', [brush('c_hn1', [Vec2(cx - 60, cy + 110), Vec2(cx + 140, cy + 120)], radius: 30)], amount: 0.6),
      ],
      snapshots: {const NodeId('h_r0'): r0, const NodeId('h_r1'): r1, const NodeId('h_r2'): r2},
    ),
  };
}

/// 一系列文档：名字 → 文档。[w]×[h] 是源图尺寸
Map<String, EditDocument> sampleDocs(int w, int h) {
  final src = sourceOf(w, h);
  final cx = w / 2, cy = h / 2;
  EditDocument doc({
    DevelopParams develop = DevelopParams.neutral,
    DocumentGeometry geometry = DocumentGeometry.identity,
    RetouchStack retouch = RetouchStack.empty,
    List<LocalAdjustment> locals = const [],
    Map<NodeId, Snapshot> snapshots = const {},
  }) => EditDocument(
    source: src,
    develop: develop,
    geometry: geometry,
    retouch: retouch,
    locals: locals,
    snapshots: snapshots,
  );

  const develop = DevelopParams(
    exposure: 0.4,
    contrast: 25,
    highlights: -30,
    shadows: 20,
    saturation: 15,
    vibrance: 10,
    temperature: 6200,
    hsl: HslBands.neutral,
  );
  const lens = LensCorrectionParams(
    distortionEnabled: true,
    distortionK1: -0.08,
    distortionScale: 1.02,
    vignettingEnabled: true,
    vignettingK1: -0.3,
    enabled: true,
    caRed: 1.0006,
    caBlue: 0.9995,
  );
  const persp = PerspectiveParams(topLeftX: 0.06, topRightX: -0.06);
  const crop = DocumentGeometry(
    orient: OrientGeometry(quarterTurns: 1, straighten: 3),
    crop: CropBox(x: 0.1037, y: 0.0731, width: 0.8, height: 0.82),
  );
  final locals = [
    localOf('l_brush', [
      BrushComponent(
        id: const NodeId('c_brush'),
        strokes: [
          strokeOf('s_b1', [Vec2(cx - 200, cy - 60), Vec2(cx - 40, cy - 90), Vec2(cx + 120, cy - 40)], radius: 40, hardness: 0.5),
          strokeOf('s_b2', [Vec2(cx - 150, cy + 80), Vec2(cx + 60, cy + 120)], radius: 25, hardness: 0.9, flow: 0.4),
          strokeOf('s_b3', [Vec2(cx - 60, cy - 80), Vec2(cx - 60, cy + 40)], radius: 15, mode: StrokeMode.erase),
        ],
      ),
    ], {'exposure': 0.8, 'saturation': -20}),
    localOf('l_grad', [
      LinearGradientComponent(id: const NodeId('c_lin'), start: Vec2(cx, h * 0.15), end: Vec2(cx + 40, h * 0.45)),
      RadialGradientComponent(
        id: const NodeId('c_rad'),
        op: MaskOp.subtract,
        center: Vec2(cx + 150, cy + 60),
        rx: 120,
        ry: 70,
        rotation: 0.4,
        feather: 0.6,
      ),
    ], {'exposure': -0.6, 'contrast': 20}),
    localOf('l_sam', [
      halfRaster('c_sam', src),
      const LuminanceRangeComponent(id: NodeId('c_lum'), curve: LumPresetCurve(LumPreset.midtones)),
    ], {'temperatureShift': 800, 'vibrance': 30}, amount: 0.8),
  ];
  // 带边缘感知的画笔组件（组件里有擦除），与不带的画笔组件、渐变组合
  final refineLocals = [
    localOf('l_refine', [
      BrushComponent(
        id: const NodeId('c_refine'),
        strokes: [
          strokeOf('s_r1', [Vec2(cx - 180, cy - 20), Vec2(cx - 20, cy - 70), Vec2(cx + 140, cy - 10)], radius: 45, hardness: 0.5),
          strokeOf('s_r2', [Vec2(cx - 90, cy + 30), Vec2(cx - 90, cy - 60)], radius: 14, mode: StrokeMode.erase),
        ],
        refine: const EdgeRefine(tolerance: 0.15, edgeStrength: 0.8),
      ),
      BrushComponent(
        id: const NodeId('c_plain'),
        strokes: [strokeOf('s_p1', [Vec2(cx + 60, cy + 90), Vec2(cx + 180, cy + 60)], radius: 30, hardness: 0.7)],
      ),
      LinearGradientComponent(
        id: const NodeId('c_rlin'),
        op: MaskOp.subtract,
        start: Vec2(cx, h * 0.8),
        end: Vec2(cx, h * 0.6),
      ),
    ], {'exposure': 0.9, 'saturation': -30}),
  ];
  final snapAt = DateTime.utc(2026, 11, 1);
  final retouch = RetouchStack(
    layers: [
      RetouchLayer(
        id: const NodeId('r_main'),
        strokes: [
          RetouchStroke(
            stroke: strokeOf('s_clone', [Vec2(cx - 120, cy + 10), Vec2(cx - 60, cy + 30)], radius: 22, hardness: 0.7),
            toolId: 'clone',
            toolVersion: 1,
            data: const OffsetToolData(Vec2(140, -60)),
          ),
          RetouchStroke(
            stroke: strokeOf('s_heal', [Vec2(cx + 80, cy - 70), Vec2(cx + 110, cy - 50)], radius: 18, hardness: 0.6),
            toolId: 'heal',
            toolVersion: 1,
            data: const OffsetToolData(Vec2(-90, 70)),
          ),
          RetouchStroke(
            stroke: strokeOf('s_spot', [Vec2(cx + 20, cy + 90)], radius: 14, hardness: 0.8),
            toolId: 'spotHeal',
            toolVersion: 1,
            data: const SpotHealData(offset: Vec2(45, 10)),
          ),
          RetouchStroke(
            stroke: strokeOf('s_hist', [Vec2(cx - 30, cy - 120), Vec2(cx + 30, cy - 120)], radius: 20),
            toolId: 'history',
            toolVersion: 1,
            data: const HistoryToolData(snapshotId: NodeId('h_before')),
          ),
        ],
      ),
    ],
  );
  final snapshots = <NodeId, Snapshot>{
    // 快照：曝光不同，没有修饰（H1 只用它的降噪和修饰层，所以历史画笔恢复的是「没有仿制」的内容）
    const NodeId('h_before'): HistorySnapshot(label: '之前', at: snapAt, fromRevision: 1),
  };
  return {
    'neutral': doc(),
    'develop': doc(develop: develop),
    'lens': doc(geometry: const DocumentGeometry(lens: lens)),
    'perspective': doc(geometry: const DocumentGeometry(perspective: persp)),
    'crop': doc(geometry: crop),
    'locals': doc(develop: develop, locals: locals),
    'retouch': doc(retouch: retouch, snapshots: snapshots),
    'everything': doc(
      develop: develop,
      geometry: const DocumentGeometry(
        lens: lens,
        perspective: persp,
        orient: OrientGeometry(quarterTurns: 1, straighten: 3),
        crop: CropBox(x: 0.1037, y: 0.0731, width: 0.8, height: 0.82),
      ),
      retouch: retouch,
      locals: locals,
      snapshots: snapshots,
    ),
    // 边缘感知（7g）：导向图是修饰之后的图，几何要重采样
    'refine': doc(develop: develop, geometry: crop, retouch: retouch, locals: refineLocals, snapshots: snapshots),
    'denoise': doc(develop: const DevelopParams(denoiseLuma: 60, denoiseColor: 60)),
    'sharpen': doc(develop: const DevelopParams(sharpenAmount: 60, sharpenRadius: 1.2)),
    'grain': doc(develop: const DevelopParams(grain: GrainParams(amount: 50, size: 1.5))),
  };
}

/// ③ 的统计项（颗粒 / 锐化 / 降噪随 LOD 变化）之外的文档
const crossLodDocs = ['neutral', 'develop', 'lens', 'perspective', 'crop', 'locals', 'retouch', 'everything'];

/// [d] 的每个画笔组件都带上自动蒙版的参数（`DocGraphBuilder.debugAutoMask` 打开时它们的覆盖率带颜色门）
EditDocument withAutoMask(EditDocument d, {double tolerance = 0.2}) => d.copyWith(
  locals: [
    for (final l in d.locals)
      l.isPlaceholder
          ? l
          : l.copyWith(
              components: [
                for (final c in l.components)
                  c is BrushComponent ? c.withRefine(EdgeRefine(tolerance: tolerance, edgeStrength: 0.5)) : c,
              ],
            ),
  ],
);
