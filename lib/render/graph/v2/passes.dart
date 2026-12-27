import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../../tiles/tile_id.dart';
import '../intermediate_format.dart';
import '../shader_registry.dart';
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

/// 在层里的像素矩形 [rect] 上画：[draw] 用层的坐标，结果是 [rect] 那么大的图（[wide]：是宽图，画布横向放大 2 倍）
Future<ui.Image> drawToRect(
  TileRect rect,
  FutureOr<void> Function(ui.Canvas canvas) draw, {
  bool wide = false,
  bool deferred = false,
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  if (wide) canvas.scale(2, 1);
  canvas.translate(-rect.left.toDouble(), -rect.top.toDouble());
  final drawing = draw(canvas);
  if (drawing is Future<void>) await drawing;
  final pic = recorder.endRecording();
  try {
    return await rasterizePass(pic, wide ? rect.width * 2 : rect.width, rect.height, deferred: deferred);
  } finally {
    pic.dispose();
  }
}

/// 把 [image] 画到它在层里的矩形 [rect] 上，在 [drawToRect] 的画布里正好一个纹素对一个纹素；默认逐字节拷贝
void drawPixels(ui.Canvas canvas, ui.Image image, TileRect rect, {ui.BlendMode blend = ui.BlendMode.src, double opacity = 1}) =>
    canvas.drawImageRect(
      image,
      ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      rect.toRect(),
      ui.Paint()
        ..blendMode = blend
        ..filterQuality = ui.FilterQuality.none
        ..color = ui.Color.fromRGBO(0, 0, 0, opacity),
    );

/// 用 [u] 的 shader 画满 [width]×[height]，然后释放 shader（[NamedUniforms.dispose]）：
/// 一个 pass 一个 shader，录制完就不再需要它，留着会一直占着输入图
Future<ui.Image> passToImage(NamedUniforms u, int width, int height, {bool deferred = false}) =>
    passToRect(u, TileRect(0, 0, width, height), deferred: deferred);

/// 用 [u] 的 shader 画层里的像素矩形 [rect]：画布平移到 [rect] 的左上角（整数），矩形仍画在层的坐标上，
/// 所以 shader 里的 `FlutterFragCoord` 是层的像素坐标，与画的是哪一块无关。结果是 [rect] 那么大的图；
/// 画完释放 shader（同 [passToImage]）。
///
/// [wide]：结果是宽图（[isWide]），默认看 [u] 是不是宽版的 shader。画布的坐标仍是像素，横向放大 2 倍画进去
Future<ui.Image> passToRect(NamedUniforms u, TileRect rect, {bool deferred = false, bool? wide}) =>
    drawToRect(rect, wide: wide ?? u.wide, deferred: deferred, (canvas) {
      canvas.drawRect(rect.toRect(), ui.Paint()..shader = u.shader);
      u.dispose();
    });

/// 画着 [width] 个像素宽的一块的 [image] 是不是宽图：一个像素占左右两个纹素（`core/wide.frag`）
bool isWide(ui.Image image, int width) {
  assert(image.width == width || image.width == width * 2, '${image.width} 个纹素宽的图画不了 $width 个像素');
  return image.width != width;
}

/// 宽图 [wide] 收成普通的 8 位图：比白亮的都是白。[wide] 不释放
Future<ui.Image> narrowImage(ShaderRegistry shaders, ui.Image wide, {bool deferred = false}) {
  final width = wide.width ~/ 2;
  final u = NamedUniforms.of(shaders, ShaderId.narrow, wide: true)
    ..vec2('uSize', width.toDouble(), wide.height.toDouble())
    ..sampler('uImage', wide);
  u.debugExpectAll(shaderUniformNames[ShaderId.narrow]!);
  return passToRect(u, TileRect(0, 0, width, wide.height), wide: false, deferred: deferred);
}

/// 宽图 [under] 上按 [coverage] × [opacity] 混进 [over]（`core/wide_mix.frag`）：三张都画着 [width] 个像素宽的同一块。
/// 都不释放
Future<ui.Image> mixWide(
  ShaderRegistry shaders,
  ui.Image under,
  ui.Image over,
  ui.Image coverage, {
  double opacity = 1,
  bool deferred = false,
}) {
  final width = under.width ~/ 2;
  final u = NamedUniforms.of(shaders, ShaderId.wideMix, wide: true)
    ..vec2('uSize', width.toDouble(), under.height.toDouble())
    ..float('uOpacity', opacity)
    ..sampler('uUnder', under)
    ..sampler('uOver', over)
    ..sampler('uCoverage', coverage);
  u.debugExpectAll(shaderUniformNames[ShaderId.wideMix]!);
  return passToImage(u, width, under.height, deferred: deferred);
}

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
