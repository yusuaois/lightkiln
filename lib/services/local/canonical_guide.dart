import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../core/geometry/raster_frame.dart';
import '../../core/geometry/vec.dart';
import '../../persistence/asset_store.dart';
import '../../render/graph/v2/doc_executor.dart';
import '../../render/graph/v2/doc_purposes.dart';
import '../../state/providers.dart';

/// SAM / 智能选区的 guide（§3.1.10）：渲染图的 `retouched` 截断点（develop 之前、修饰层之后，
/// 规范空间 C），读回一次。结果栅格的 frame 就是 guide 的 frame，不经过任何裁剪数学
class CanonicalGuide {
  final Uint8List rgba;
  final RasterFrame frame;

  /// guide 内容的身份：截断点之前执行的节点（源图、降噪、修饰段）的指纹 + 源图身份。
  /// 改几何、调色、局部调整都不变，SAM 的 embedding 不必重算（§3.1.10）
  final int signature;

  const CanonicalGuide(this.rgba, this.frame, this.signature);

  int get width => frame.width;
  int get height => frame.height;

  /// 屏幕点（输出空间归一化 0..1）→ guide 像素（连续坐标）。落在几何定义域外时为 null
  static Vec2? seedToGuide(EditDocument doc, RasterFrame frame, ui.Offset outNorm) {
    final chain = doc.chain;
    final out = chain.outputSize;
    final c = chain.toCanonical(
      Vec2(outNorm.dx * out.width, outNorm.dy * out.height),
    );
    if (c == null) return null;
    return frame.toPixel(c);
  }

  /// guide 像素 → C（写进 provenance 的种子）
  Vec2 toCanonical(Vec2 px) => Vec2(
    frame.extent.left + px.x * frame.extent.width / frame.width,
    frame.extent.top + px.y * frame.extent.height / frame.height,
  );

  /// 当前文档、当前图片的 guide。没有图片 / 文档 / shader 时为 null
  static Future<CanonicalGuide?> render(
    WidgetRef ref,
    EditDocument doc,
    DocPurpose purpose,
  ) async {
    final shaders = ref.read(shaderRegistryProvider).value;
    final image = ref.read(imageNotifierProvider).value;
    if (shaders == null || image == null) return null;
    // 换照片时文档先换、图后到：不是同一张，就当还没有图
    if (image.path != ref.read(documentProvider).path) return null;
    final result = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: doc,
        purpose: purpose,
        source: CanonicalSource(image.uiImage, doc.source),
      ),
    );
    try {
      final bd = await result.image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      if (bd == null) return null;
      return CanonicalGuide(
        bd.buffer.asUint8List(),
        result.canonicalFrame!,
        Object.hash(
          Object.hashAll(result.manifest.nodes),
          result.manifest.sourceIdentity,
        ),
      );
    } finally {
      result.dispose();
    }
  }

  /// 0..1 的软蒙版 → 栅格组件（资产按内容寻址）
  RasterComponent toRaster(
    Float32List mask, {
    required RasterProvenance provenance,
  }) {
    final w = frame.width, h = frame.height;
    final px = Uint8List(w * h);
    for (var i = 0; i < w * h; i++) {
      final v = (mask[i] * 255.0).round();
      px[i] = v < 0 ? 0 : (v > 255 ? 255 : v);
    }
    final asset = MaskAsset(px, w, h);
    return RasterComponent(
      id: NodeId.generate(NodeId.component),
      asset: AssetRef(asset.id, w, h, px),
      frame: frame,
      provenance: provenance,
    );
  }
}
