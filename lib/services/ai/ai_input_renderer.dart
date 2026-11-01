import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:image/image.dart' as img_pkg;
import 'package:path_provider/path_provider.dart';

import '../../core/models/adjustment_params.dart';
import '../../render/graph/purpose_table.dart';
import '../../render/graph/render_executor.dart';
import '../../render/graph/shader_registry.dart';

class AIInputRenderer {
  /// 与预览同一张渲染图（[Purpose.aiInput]：源图全尺寸），再在 isolate 里缩到 [maxEdge]
  static Future<String> renderToTempFile(
    ShaderRegistry shaders, {
    required ui.Image sourceImage,
    required AdjustmentParams params,
    int maxEdge = 768,
    int jpegQuality = 85,
  }) async {
    final result = await RenderExecutor.renderOnce(
      shaders,
      RenderRequest(
        document: params,
        purpose: Purpose.aiInput,
        source: sourceImage,
      ),
    );
    final rendered = result.image;

    final byteData = await rendered.toByteData(
      format: ui.ImageByteFormat.rawRgba,
    );
    final w = rendered.width;
    final h = rendered.height;
    rendered.dispose();
    if (byteData == null) throw Exception('Failed to read rendered RGBA');
    final rgbaBytes = byteData.buffer.asUint8List();

    final jpegBytes = await Isolate.run(() {
      var image = img_pkg.Image.fromBytes(
        width: w,
        height: h,
        bytes: rgbaBytes.buffer,
        order: img_pkg.ChannelOrder.rgba,
      );
      final longest = math.max(w, h);
      if (longest > maxEdge) {
        final scale = maxEdge / longest;
        image = img_pkg.copyResize(
          image,
          width: (w * scale).round(),
          height: (h * scale).round(),
          interpolation: img_pkg.Interpolation.cubic,
        );
      }
      return img_pkg.encodeJpg(image, quality: jpegQuality);
    });

    final tempDir = await getTemporaryDirectory();
    final path =
        '${tempDir.path}/e4pix_ai_${DateTime.now().millisecondsSinceEpoch}.jpg';
    await File(path).writeAsBytes(jpegBytes);
    return path;
  }
}
