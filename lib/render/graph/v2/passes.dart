import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../../tiles/tile_id.dart';
import '../intermediate_format.dart';
import '../shader_registry.dart';
import 'named_uniforms.dart';

/// Records a canvas of [width]×[height] and rasterizes it. The render graph allocates render
/// targets only here and in [rasterizePass]; the intermediate format switch decides their format.
///
/// With [deferred], as in the other functions of this file, does not wait until the pass is
/// submitted (`rasterizePass`). Live frames use this: each result is read only by the next pass of
/// the same frame, and the last one goes to the screen. For the duties of the caller see
/// `rasterizePass`.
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

/// Draws on the pixel rectangle [rect] of a layer. [draw] uses layer coordinates and the result has
/// the size of [rect]. With [wide] the result is a wide image and the canvas is scaled by 2
/// horizontally.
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

/// Draws [image] at its rectangle [rect] of the layer, texel for texel on a canvas of [drawToRect].
/// Copies bytes exactly by default.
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

/// Fills [width]×[height] with the shader of [u] and disposes the shader ([NamedUniforms.dispose]).
/// Each pass has its own shader, which would otherwise keep the input images alive.
Future<ui.Image> passToImage(NamedUniforms u, int width, int height, {bool deferred = false}) =>
    passToRect(u, TileRect(0, 0, width, height), deferred: deferred);

/// Draws the pixel rectangle [rect] of a layer with the shader of [u] and disposes the shader, like
/// [passToImage].
///
/// The canvas is translated by whole pixels and the rectangle is drawn in layer coordinates, so
/// `FlutterFragCoord` is the layer pixel position whichever part is drawn. The result has the size
/// of [rect].
///
/// [wide] makes the result a wide image ([isWide]); by default this follows the shader variant of
/// [u]. Canvas coordinates stay pixels, scaled by 2 horizontally.
Future<ui.Image> passToRect(NamedUniforms u, TileRect rect, {bool deferred = false, bool? wide}) =>
    drawToRect(rect, wide: wide ?? u.wide, deferred: deferred, (canvas) {
      canvas.drawRect(rect.toRect(), ui.Paint()..shader = u.shader);
      u.dispose();
    });

/// Whether [image], which shows [width] pixels per row, is a wide image: each pixel takes two
/// texels side by side (`core/wide.frag`).
bool isWide(ui.Image image, int width) {
  assert(image.width == width || image.width == width * 2, 'an image ${image.width} texels wide cannot show $width pixels');
  return image.width != width;
}

/// Narrows [wide] to an 8-bit image. Everything brighter than white becomes white. Does not dispose
/// [wide].
Future<ui.Image> narrowImage(ShaderRegistry shaders, ui.Image wide, {bool deferred = false}) {
  final width = wide.width ~/ 2;
  final u = NamedUniforms.of(shaders, ShaderId.narrow, wide: true)
    ..vec2('uSize', width.toDouble(), wide.height.toDouble())
    ..sampler('uImage', wide);
  u.debugExpectAll(shaderUniformNames[ShaderId.narrow]!);
  return passToRect(u, TileRect(0, 0, width, wide.height), wide: false, deferred: deferred);
}

/// Mixes [over] into [under] by [coverage] × [opacity] (`core/wide_mix.frag`). All three show the
/// same part, [width] pixels wide. Disposes none of them.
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

/// Converts a single-channel 8-bit mask, the asset of a raster component, to a coverage image of
/// premultiplied white: each pixel is (v, v, v, v). Alpha is v whether the engine treats raw pixels
/// as premultiplied or not, and coverage is read only from alpha.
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
