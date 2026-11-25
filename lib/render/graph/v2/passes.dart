import 'dart:typed_data';
import 'dart:ui' as ui;

import '../../tiles/tile_id.dart';
import '../intermediate_format.dart';
import 'named_uniforms.dart';

/// 录制一个 [width]×[height] 的画布并栅格化（新管线分配渲染目标只走这里和
/// [rasterizePass]，格式由中间格式开关决定）。
///
/// [deferred]（这个文件里的几个入口都有）：不等这个 pass 提交完（`rasterizePass` 的 `deferred`）。实时会话每帧的
/// pass 用它（阶段 7b）：结果只被同一帧里紧接着的 pass 读，最后一个直接交给画面，一个都不等——手机上逐个等要
/// 15–24 ms，不等时这些 pass 在栅格线程上约 10 ms，排在显示它的那一帧前面。调用方的责任见 `rasterizePass`
Future<ui.Image> drawToImage(
  int width,
  int height,
  void Function(ui.Canvas canvas) draw, {
  bool deferred = false,
}) async {
  final recorder = ui.PictureRecorder();
  draw(ui.Canvas(recorder));
  final pic = recorder.endRecording();
  try {
    return await rasterizePass(pic, width, height, deferred: deferred);
  } finally {
    pic.dispose();
  }
}

/// 用 [u] 的 shader 画满 [width]×[height]，然后释放 shader（[NamedUniforms.dispose]）：
/// 一个 pass 一个 shader，录制完就不再需要它，留着会一直占着输入图
Future<ui.Image> passToImage(NamedUniforms u, int width, int height, {bool deferred = false}) {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawRect(
    ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    ui.Paint()..shader = u.shader,
  );
  final pic = recorder.endRecording();
  u.dispose();
  return rasterizePass(pic, width, height, deferred: deferred).whenComplete(pic.dispose);
}

/// 用 [u] 的 shader 画层里的像素矩形 [rect]：画布平移到 [rect] 的左上角（整数），矩形仍画在层的坐标上，
/// 所以 shader 里的 `FlutterFragCoord` 是层的像素坐标，与画的是哪一块无关。结果是 [rect] 那么大的图；
/// 画完释放 shader（同 [passToImage]）
Future<ui.Image> passToRect(NamedUniforms u, TileRect rect, {bool deferred = false}) {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder)
    ..translate(-rect.left.toDouble(), -rect.top.toDouble())
    ..drawRect(rect.toRect(), ui.Paint()..shader = u.shader);
  final pic = recorder.endRecording();
  u.dispose();
  return rasterizePass(pic, rect.width, rect.height, deferred: deferred).whenComplete(pic.dispose);
}

/// 把 [src] 整张缩放到 [width]×[height]（FilterQuality.low：双线性；缩小一半时正好是 2×2 盒式平均）
Future<ui.Image> resizeImage(ui.Image src, int width, int height) => drawToImage(
  width,
  height,
  (c) => c.drawImageRect(
    src,
    ui.Rect.fromLTWH(0, 0, src.width.toDouble(), src.height.toDouble()),
    ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    ui.Paint()..filterQuality = ui.FilterQuality.low,
  ),
);

/// 单通道 8 位蒙版（栅格组件的资产）→ 预乘白色的覆盖率图：每个像素 (v, v, v, v)。
/// 无论引擎把原始像素当作预乘还是非预乘，alpha 都是 v（覆盖率只读 alpha）
Future<ui.Image> maskToImage(Uint8List pixels, int width, int height) async {
  final rgba = Uint8List(width * height * 4);
  for (var i = 0; i < width * height; i++) {
    final v = pixels[i];
    rgba[i * 4] = v;
    rgba[i * 4 + 1] = v;
    rgba[i * 4 + 2] = v;
    rgba[i * 4 + 3] = v;
  }
  final buf = await ui.ImmutableBuffer.fromUint8List(rgba);
  final desc = ui.ImageDescriptor.raw(
    buf,
    width: width,
    height: height,
    pixelFormat: ui.PixelFormat.rgba8888,
  );
  final codec = await desc.instantiateCodec();
  try {
    return (await codec.getNextFrame()).image;
  } finally {
    codec.dispose();
    desc.dispose();
    buf.dispose();
  }
}
