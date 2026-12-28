import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:image/image.dart' as img_pkg;
import 'package:path_provider/path_provider.dart';

import '../../core/document/document.dart';
import '../../render/graph/shader_registry.dart';
import '../../render/graph/v2/doc_executor.dart';
import '../../render/graph/v2/doc_lod.dart';
import '../../render/graph/v2/doc_purposes.dart';

class AIInputRenderer {
  /// Renders the photo with the render graph of the preview ([DocPurpose.aiInput], a level whose
  /// long edge is at most 2 × [maxEdge]), then reduces it to [maxEdge] in an isolate.
  static Future<String> renderToTempFile(
    ShaderRegistry shaders, {
    required ui.Image sourceImage,
    required EditDocument params,
    int maxEdge = 768,
    int jpegQuality = 85,
  }) async {
    // [sourceImage] may be replaced and disposed while this renders.
    final source = sourceImage.clone();
    final ui.Image rendered;
    try {
      final result = await DocRenderExecutor(shaders).render(
        DocRenderRequest(
          document: params,
          purpose: DocPurpose.aiInput,
          source: CanonicalSource(source, params.source, identityOf: sourceImage),
          outputLod: wholeImageLod(params, DocPurpose.aiInput, 2 * maxEdge),
        ),
      );
      rendered = result.image;
    } finally {
      source.dispose();
    }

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
        '${tempDir.path}/lightkiln_ai_${DateTime.now().millisecondsSinceEpoch}.jpg';
    await File(path).writeAsBytes(jpegBytes);
    return path;
  }
}
