import 'dart:async';
import 'dart:developer' as dev;
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import '../../core/theme/app_colors.dart';

import '../../core/models/watermark_config.dart';
import '../../native/raw_bridge.dart';
import '../../services/watermark/watermark_logo_loader.dart';
import '../../utils/image_loader_util.dart';
import '../gpu_limits.dart';
import '../tiles/tile_id.dart';
import '../watermark_geometry.dart';
import 'export_pixels.dart';

/// 水印合成逐块画时，每一块用到的原图不超过这么大见方（原图的像素）；原图不缩小时也就是画布上一块的边长。
/// 与导出渲染的块一样大（阶段 6 子步骤 f 在手机上量的：2048 的块 pass 数少、显存里只有十几 MB 一张的纹理）
const int kWatermarkTileEdge = 2048;

/// 水印合成被 `isCancelled` 取消
class WatermarkCancelled implements Exception {
  const WatermarkCancelled();

  @override
  String toString() => 'WatermarkCancelled';
}

/// 纯离屏 Canvas 水印边框合成器
///
/// 使用 [WatermarkGeometry] 统一布局 + 动态 scale 因子：
///   scale = fullResW × imageScale / geometry.imageRect.width
///
/// 所有尺寸 = geometry 参考值 × scale，保证与预览比例 100% 一致
/// 文本使用 [ParagraphBuilder] 在导出分辨率上重绘，Logo 从源文件重新解码
class WatermarkExporter {
  WatermarkExporter._();

  /// 测试用：代替按 [kWatermarkTileEdge] 算出的块边长（小图上也能测到多块）。null = 按常量
  @visibleForTesting
  static int? debugTileEdge;

  /// 合成水印边框（阶段 6 子步骤 f：整幅图在 CPU 缓冲里，画布逐块画）。
  ///
  /// [image] 是全分辨率的渲染结果（已裁剪、已调色；超分之后的话是超分的结果），不在这里释放。返回新分配的
  /// 画布（调用方释放）。
  ///
  /// 画布按块画：每一块录制同一组绘制命令（背景、阴影、原图、Logo、文字，坐标都是整幅画布上的，画布平移到
  /// 这一块的左上角），原图只上传这一块用到的那部分（外扩几个像素给重采样的核）。所以显存里只有一块那么大的
  /// 纹理，画布、原图的边长都可以超过 GPU 的最大纹理边长。块的边长按原图的缩放比例取，让每块用到的原图
  /// 不超过 [kWatermarkTileEdge] 见方。
  ///
  /// [isCancelled] 在块之间检查，命中时抛 [WatermarkCancelled]；任何一块失败整次合成失败，已分配的都释放
  static Future<ExportPixels> composite({
    required ExportPixels image,
    required WatermarkConfig config,
    required RawMetadata? metadata,
    bool Function()? isCancelled,
  }) async {
    final w = image.width, h = image.height;
    // ── 1. 几何布局（参考画布） ──
    final hasLogo = watermarkHasLogo(config);
    final exifStr = resolveWatermarkExif(config, metadata);
    final geometry = WatermarkGeometry.compute(
      imageAspectRatio: w / h,
      config: config,
      hasLogo: hasLogo,
      showExif: exifStr != null,
    );

    // ── 2. 导出缩放因子、原图的位置（整像素） ──
    final scale = geometry.exportScale(w);
    final placement = imagePlacement(geometry, w, h);
    final (cw, ch) = _canvasSize(geometry, w, placement);
    final imageDst = placement.toRect();
    // 原图不缩放：逐像素拷贝（最近邻 1:1），不重采样
    final oneToOne = placement.width == w && placement.height == h;
    dev.log(
      '══╣ WatermarkExport Geometry Dump ╠══\n'
      '  inputImageSize        = $w×$h\n'
      '  calculatedScale       = ${scale.toStringAsFixed(4)}\n'
      '  FinalCanvasSize       = $cw×$ch\n'
      '  finalDrawRect (image) = $imageDst\n'
      '  ── reference geometry ──\n'
      '  $geometry',
      name: 'WatermarkExporter',
    );

    ui.Image? logoImg;
    ui.Image? bgBlur;
    ui.Image? customBg;
    ExportPixels? out;
    try {
      // ── 3. Logo（源文件重新解码）、EXIF 段落（导出分辨率）、背景图 ──
      if (hasLogo) logoImg = await WatermarkLogoLoader.load(config);
      final exifPara = exifStr == null ? null : _buildExifParagraph(exifStr, config, scale, geometry);
      exifPara?.layout(
        ui.ParagraphConstraints(width: (geometry.infoRect.width - 2 * geometry.textPad) * scale),
      );
      if (config.backgroundType == BackgroundType.blurredOriginal) {
        bgBlur = await _makeBlurBg(image, config.blurRadius, scale, cw, ch);
      } else if (config.backgroundType == BackgroundType.image &&
          config.customBackgroundPath != null) {
        customBg = await loadWatermarkFileImage(config.customBackgroundPath!);
      }
      final layers = _Layers(
        config: config,
        geometry: geometry,
        scale: scale,
        canvasW: cw,
        canvasH: ch,
        imageDst: imageDst,
        imageOneToOne: oneToOne,
        logo: logoImg,
        exif: exifPara,
        background: bgBlur ?? customBg,
      );

      // ── 4. 逐块画 ──
      // 原图 → 画布的缩放（≤ 1）；块的边长让每块用到的原图不超过 kWatermarkTileEdge 见方
      final sx = imageDst.width / w, sy = imageDst.height / h;
      final shrink = math.min(1.0, math.min(sx, sy));
      // 也不超过最大纹理边长的一半（这一块的画布、它用到的那部分原图都要放得进一张纹理）
      final maxTexture = GpuLimits.maxTextureSize ?? await GpuLimits.probe();
      final edge =
          debugTileEdge ??
          math.max(
            64,
            math.min(
              math.min(kWatermarkTileEdge, (maxTexture * shrink).floor() ~/ 2),
              math.max(256, (kWatermarkTileEdge * shrink).floor()),
            ),
          );
      // 重采样读到的邻域（原图像素）：三次核 2 个纹素；缩小时带 mipmap 的后端按缩小倍数放大。1:1 拷贝不读邻域
      final margin = oneToOne ? 0 : (2 / shrink).ceil() + 2;
      // 缩小时把每块用到的原图对齐到 16 的整倍数：各块的 mipmap 落在同一个网格上，相邻两块在接缝两边取到的是
      // 同一组平均值
      final align = shrink < 1 ? 16 : 1;
      final result = out = ExportPixels.allocate(cw, ch);
      final cornerR = math.min(
        geometry.cornerRadius * scale,
        math.min(imageDst.width, imageDst.height) / 2,
      );
      final xs = tileCuts(cw, edge, imageDst.left, imageDst.right, cornerR);
      final ys = tileCuts(ch, edge, imageDst.top, imageDst.bottom, cornerR);
      final tiles = [
        for (var j = 0; j + 1 < ys.length; j++)
          for (var i = 0; i + 1 < xs.length; i++) TileRect(xs[i], ys[j], xs[i + 1], ys[j + 1]),
      ];
      for (final tile in tiles) {
        if (isCancelled?.call() ?? false) throw const WatermarkCancelled();
        // 这一块里的原图：画布上的范围 → 原图的像素范围，外扩 margin，裁到图内
        final hit = tile.toRect().intersect(imageDst);
        ui.Image? part;
        ui.Rect? partDst;
        if (hit.width > 0 && hit.height > 0) {
          // 向外取整到 align 的整倍数（先钳到 ≥ 0：Dart 的 ~/ 向零取整）
          int down(double v) => math.max(0, v.floor() - margin) ~/ align * align;
          int up(double v) => (math.max(0, v.ceil() + margin) + align - 1) ~/ align * align;
          final src = TileRect(
            down((hit.left - imageDst.left) / sx),
            down((hit.top - imageDst.top) / sy),
            up((hit.right - imageDst.left) / sx),
            up((hit.bottom - imageDst.top) / sy),
          ).intersect(TileRect(0, 0, w, h));
          if (!src.isEmpty) {
            part = await _upload(image.readRect(src), src.width, src.height);
            // 整幅原图画在 imageDst 上时这一部分落在哪里（图的边就用 imageDst 的边，不经过乘除）
            partDst = ui.Rect.fromLTRB(
              src.left == 0 ? imageDst.left : imageDst.left + src.left * sx,
              src.top == 0 ? imageDst.top : imageDst.top + src.top * sy,
              src.right == w ? imageDst.right : imageDst.left + src.right * sx,
              src.bottom == h ? imageDst.bottom : imageDst.top + src.bottom * sy,
            );
          }
        }
        try {
          final rec = ui.PictureRecorder();
          final cvs = ui.Canvas(rec, ui.Rect.fromLTWH(0, 0, tile.width.toDouble(), tile.height.toDouble()));
          cvs.translate(-tile.left.toDouble(), -tile.top.toDouble());
          // 这一块里有没有圆角：圆角的外包矩形（原图四个角上半径见方的一块）与它相交
          final r = cornerR + 1;
          final hasCorner =
              cornerR > 0.5 &&
              (tile.left < imageDst.left + r || tile.right > imageDst.right - r) &&
              (tile.top < imageDst.top + r || tile.bottom > imageDst.bottom - r) &&
              tile.toRect().overlaps(imageDst.inflate(1));
          layers.paint(cvs, part, partDst, roundedClip: hasCorner);
          final pic = rec.endRecording();
          final ui.Image tileImage;
          try {
            tileImage = await pic.toImage(tile.width, tile.height);
          } finally {
            pic.dispose();
          }
          try {
            if (tileImage.width != tile.width || tileImage.height != tile.height) {
              throw TextureTooLarge(tile.width, tile.height, GpuLimits.maxTextureSize);
            }
            final bd = await tileImage.toByteData(format: ui.ImageByteFormat.rawRgba);
            if (bd == null) throw StateError('水印合成：读回失败');
            result.writeRect(tile, bd.buffer.asUint8List());
          } finally {
            tileImage.dispose();
          }
        } finally {
          part?.dispose();
        }
      }
      out = null;
      return result;
    } finally {
      out?.dispose();
      bgBlur?.dispose();
      customBg?.dispose();
      logoImg?.dispose();
    }
  }

  /// 原图在导出画布上的位置：**整像素**（左上角、宽高都四舍五入）。
  ///
  /// 参考布局换算过来的位置一般是小数（边框宽 × 缩放因子）。画在小数位置上时整幅原图都要重采样（原图缩放
  /// 1.0 时也是，比不带水印的导出软），四条直边各有一行半透明的像素。对齐之后：缩放 1.0 时宽高就是原图的
  /// 宽高，[composite] 用最近邻 1:1 画，照片区域与不带水印的导出逐位相同；其他缩放下四条直边落在像素边界上，
  /// 没有半透明的边。位置最多挪半个像素，宽高各最多差半个像素
  static TileRect imagePlacement(WatermarkGeometry geometry, int imageWidth, int imageHeight) {
    final scale = geometry.exportScale(imageWidth);
    // 参考布局里原图的宽高 × scale 就是原图的宽高 × imageScale；直接用后者，1.0 时没有浮点误差
    return TileRect.fromLTWH(
      (geometry.imageRect.left * scale).round(),
      (geometry.imageRect.top * scale).round(),
      math.max(1, (imageWidth * geometry.imageScale).round()),
      math.max(1, (imageHeight * geometry.imageScale).round()),
    );
  }

  /// 导出画布的宽高：参考画布 × 缩放因子向上取整，并且装得下取整后的原图
  static (int, int) _canvasSize(WatermarkGeometry geometry, int imageWidth, TileRect placement) {
    final size = geometry.exportCanvasSize(imageWidth);
    return (math.max(size.width.ceil(), placement.right), math.max(size.height.ceil(), placement.bottom));
  }

  /// [composite] 对一张 [width]×[height] 的图用的布局：画布的宽高、原图在画布上的位置（测试用）
  @visibleForTesting
  static ({int canvasWidth, int canvasHeight, TileRect image}) debugLayout({
    required int width,
    required int height,
    required WatermarkConfig config,
    required RawMetadata? metadata,
  }) {
    final geometry = WatermarkGeometry.compute(
      imageAspectRatio: width / height,
      config: config,
      hasLogo: watermarkHasLogo(config),
      showExif: resolveWatermarkExif(config, metadata) != null,
    );
    final placement = imagePlacement(geometry, width, height);
    final (cw, ch) = _canvasSize(geometry, width, placement);
    return (canvasWidth: cw, canvasHeight: ch, image: placement);
  }

  /// 画布一个方向上（长 [size]）块的边界：0、…、[size]，每块不超过 [edge]，并且**没有边界落在圆角的范围里**
  /// （原图在这个方向上占 [lo]..[hi]，圆角半径 [radius]：`[lo, lo + radius]` 和 `[hi − radius, hi]`）。
  ///
  /// 为什么：圆角是一条曲线，被画布的边界切开时，Skia 的软件光栅先把曲线在边界处切断再细分，切断后的那一段
  /// 与没切时差零点几个像素，弧上的抗锯齿像素会差十几到几十级（flutter_tester 上量到的；直线的边没有这个
  /// 问题）。圆角整个落在一块里就与画整幅时相同。圆角的范围连同它外面的边框算作一段（比 [edge] 长时在边框里
  /// 再分），所以这一段可以比 [edge] 长，最长是圆角半径那么长
  @visibleForTesting
  static List<int> tileCuts(int size, int edge, double lo, double hi, double radius) {
    final cuts = <int>{0, size};
    // 不能切开的范围：[a, b)、[c, d)
    var keep = <(int, int)>[];
    if (radius > 0.5) {
      final a = math.max(0, lo.floor() - 1), b = math.min(size, (lo + radius).ceil() + 1);
      final c = math.max(0, (hi - radius).floor() - 1), d = math.min(size, hi.ceil() + 1);
      keep = b >= c ? [(a, d)] : [(a, b), (c, d)];
      for (final (p, q) in keep) {
        cuts
          ..add(p)
          ..add(q);
      }
    }
    final sorted = cuts.toList()..sort();
    final out = <int>[0];
    for (var i = 0; i + 1 < sorted.length; i++) {
      final p = sorted[i], q = sorted[i + 1];
      if (q <= p) continue;
      final whole = keep.any((k) => k.$1 == p && k.$2 == q);
      final n = whole ? 1 : (q - p + edge - 1) ~/ edge;
      for (var k = 1; k <= n; k++) {
        out.add(p + (q - p) * k ~/ n);
      }
    }
    return out;
  }

  static Future<ui.Image> _upload(Uint8List rgba, int width, int height) async {
    final c = Completer<ui.Image>();
    ui.decodeImageFromPixels(rgba, width, height, ui.PixelFormat.rgba8888, c.complete);
    return checkDecodedSize(await c.future, width, height);
  }

  /// 模糊背景：原图的缩略图（长边 ≤ 256，CPU 上按块平均，在 isolate 里）→ 在缩略图上模糊。画布上再把它
  /// 拉伸铺满（[_Layers.paint]）。与预览 [_BlurredBackgroundLayer] 相同的两阶段做法
  static Future<ui.Image> _makeBlurBg(
    ExportPixels src,
    double sigma,
    double exportScale,
    int tw,
    int th,
  ) async {
    final b = computeBlurParams(
      srcWidth: src.width.toDouble(),
      srcHeight: src.height.toDouble(),
      blurSigma: sigma,
      refCanvasWidth: tw / exportScale,
      refCanvasHeight: th / exportScale,
    );
    final address = src.address, sw = src.width, sh = src.height;
    final thumbW = b.thumbW, thumbH = b.thumbH;
    final thumbBytes = await Isolate.run(() => _boxThumb(address, sw, sh, thumbW, thumbH));
    final thumb = await _upload(thumbBytes, thumbW, thumbH);
    try {
      final r1 = ui.PictureRecorder();
      final c1 = ui.Canvas(r1);
      c1.saveLayer(
        ui.Rect.fromLTWH(0, 0, thumbW.toDouble(), thumbH.toDouble()),
        ui.Paint()
          ..imageFilter = ui.ImageFilter.blur(
            sigmaX: b.compensatedSigma.clamp(0.0, 50.0),
            sigmaY: b.compensatedSigma.clamp(0.0, 50.0),
            tileMode: ui.TileMode.clamp,
          ),
      );
      c1.drawImage(thumb, ui.Offset.zero, ui.Paint());
      c1.restore();
      final p1 = r1.endRecording();
      try {
        return await p1.toImage(thumbW, thumbH);
      } finally {
        p1.dispose();
      }
    } finally {
      thumb.dispose();
    }
  }

  /// [sw]×[sh] 的 RGBA（地址 [address]）缩小成 [tw]×[th]：每个缩略图像素 = 落进它的那些源像素的平均。
  /// 缩小倍数大时隔几个像素取一个（每个缩略图像素至少取 8×8 个样本）：结果还要模糊，不需要全取
  static Uint8List _boxThumb(int address, int sw, int sh, int tw, int th) {
    final src = ExportPixels.view(address, sw, sh).bytes;
    final sum = Uint32List(tw * th * 4);
    final count = Uint32List(tw * th);
    final step = math.max(1, math.min(sw ~/ tw, sh ~/ th) ~/ 8);
    for (var y = 0; y < sh; y += step) {
      final ty = math.min(th - 1, y * th ~/ sh);
      for (var x = 0; x < sw; x += step) {
        final tx = math.min(tw - 1, x * tw ~/ sw);
        final t = ty * tw + tx;
        final s = (y * sw + x) * 4, d = t * 4;
        sum[d] += src[s];
        sum[d + 1] += src[s + 1];
        sum[d + 2] += src[s + 2];
        sum[d + 3] += src[s + 3];
        count[t]++;
      }
    }
    final out = Uint8List(tw * th * 4);
    for (var t = 0; t < tw * th; t++) {
      final n = count[t];
      if (n == 0) continue;
      for (var c = 0; c < 4; c++) {
        out[t * 4 + c] = (sum[t * 4 + c] + (n >> 1)) ~/ n;
      }
    }
    return out;
  }

  // ────────────────────────────────────────────────────────────
  // EXIF 段落（使用 ParagraphBuilder，矢量文本）
  // ────────────────────────────────────────────────────────────

  static ui.Paragraph _buildExifParagraph(
    String text,
    WatermarkConfig config,
    double scale,
    WatermarkGeometry geometry,
  ) {
    final tc = config.colorMode == WatermarkColorMode.light
        ? const Color(0xFFFFFFFF)
        : const Color(0xFF000000);
    final fw = fontWeightFromIndex(config.fontWeightIndex);
    final ts = TextStyle(
      fontSize: geometry.fontSize * scale,
      fontWeight: fw,
      color: tc.withValues(alpha: config.textOpacity),
      fontFamily: config.fontFamily,
    );
    final pb =
        ui.ParagraphBuilder(
            ui.ParagraphStyle(
              textAlign: TextAlign.center,
              maxLines: 3,
              ellipsis: '…',
              textDirection: ui.TextDirection.ltr,
            ),
          )
          ..pushStyle(_toUiStyle(ts))
          ..addText(text);
    return pb.build();
  }

  // ────────────────────────────────────────────────────────────
  // 工具
  // ────────────────────────────────────────────────────────────

  static ui.TextStyle _toUiStyle(TextStyle ts) => ui.TextStyle(
    color: ts.color != null
        ? ui.Color.fromARGB(
            (ts.color!.a * 255).round(),
            (ts.color!.r * 255).round(),
            (ts.color!.g * 255).round(),
            (ts.color!.b * 255).round(),
          )
        : null,
    fontSize: ts.fontSize,
    fontWeight: ts.fontWeight,
    fontFamily: ts.fontFamily,
  );
}

/// 水印画布上的全部图层（坐标都是整幅画布上的像素）：每一块用同一组命令画一遍
class _Layers {
  final WatermarkConfig config;
  final WatermarkGeometry geometry;
  final double scale;
  final int canvasW, canvasH;

  /// 原图在画布上的位置（整像素，[WatermarkExporter.imagePlacement]）
  final ui.Rect imageDst;

  /// 原图不缩放：[imageDst] 的宽高就是原图的宽高，1:1 画、不重采样
  final bool imageOneToOne;
  final ui.Image? logo;

  /// 已经排好版的 EXIF 段落
  final ui.Paragraph? exif;

  /// 铺满画布的背景图（模糊后的缩略图，或者自定义背景）；纯色背景、或者图片加载失败时为 null
  final ui.Image? background;

  const _Layers({
    required this.config,
    required this.geometry,
    required this.scale,
    required this.canvasW,
    required this.canvasH,
    required this.imageDst,
    required this.imageOneToOne,
    required this.logo,
    required this.exif,
    required this.background,
  });

  /// [part]：原图的一部分（或整张），画在 [partDst]（它在整幅画布上的位置）；这一块里没有原图时为 null。
  ///
  /// [roundedClip]：这一块里有原图的圆角，用圆角矩形裁剪；否则这一块里只有原图的直边（或内部），用矩形裁剪，
  /// 两者在这一块里是同一个形状。不能一律用圆角矩形裁剪：后端按画布的范围选裁剪的实现（圆角不在画布里时
  /// 化简成矩形），选法随块的大小变，直边上那一行抗锯齿像素会差几十级（Windows 的 GPU 后端上量到）。
  /// 含圆角的块在任何分法下都是同一个矩形（[WatermarkExporter.tileCuts]），其余的块都用矩形裁剪，所以怎么分
  /// 结果都一样
  void paint(ui.Canvas cvs, ui.Image? part, ui.Rect? partDst, {required bool roundedClip}) {
    final canvas = ui.Rect.fromLTWH(0, 0, canvasW.toDouble(), canvasH.toDouble());
    final cornerR = geometry.cornerRadius * scale;

    // ── 背景 ──
    final bg = background;
    if (config.backgroundType == BackgroundType.solidColor) {
      cvs.drawRect(canvas, ui.Paint()..color = config.backgroundColor);
    } else if (bg != null) {
      cvs.drawImageRect(
        bg,
        ui.Rect.fromLTWH(0, 0, bg.width.toDouble(), bg.height.toDouble()),
        canvas,
        ui.Paint()..filterQuality = ui.FilterQuality.low,
      );
    } else {
      cvs.drawRect(canvas, ui.Paint()..color = AppColors.fallbackBg);
    }

    // ── 阴影 ──
    if (config.shadowIntensity > 0.001) {
      final shadowAlpha = (config.shadowIntensity * 0.6 * 255).round().clamp(0, 255);
      cvs.drawRRect(
        ui.RRect.fromRectAndRadius(
          imageDst.shift(ui.Offset(0, geometry.shadowOffsetY * scale)),
          ui.Radius.circular(cornerR),
        ),
        ui.Paint()
          ..color = ui.Color.fromARGB(shadowAlpha, 0, 0, 0)
          ..maskFilter = ui.MaskFilter.blur(ui.BlurStyle.normal, geometry.shadowBlur * scale),
      );
    }

    // ── 原图（圆角裁剪） ──
    if (part != null) {
      cvs.save();
      if (roundedClip) {
        cvs.clipRRect(ui.RRect.fromRectAndRadius(imageDst, ui.Radius.circular(cornerR)));
      } else {
        cvs.clipRect(imageDst);
      }
      cvs.drawImageRect(
        part,
        ui.Rect.fromLTWH(0, 0, part.width.toDouble(), part.height.toDouble()),
        partDst!,
        // 1:1 时 partDst 与这部分原图一样大、落在整像素上：最近邻就是逐像素拷贝
        ui.Paint()..filterQuality = imageOneToOne ? ui.FilterQuality.none : ui.FilterQuality.high,
      );
      cvs.restore();
    }

    // ── Logo + EXIF（infoRect 内垂直居中） ──
    final logoImg = logo;
    final para = exif;
    if (logoImg == null && para == null) return;
    final infoL = geometry.infoRect.left * scale, infoT = geometry.infoRect.top * scale;
    final infoW = geometry.infoRect.width * scale, infoH = geometry.infoRect.height * scale;
    final textPad = geometry.textPad * scale;
    final logoH = geometry.logoMaxH * scale;
    var contentH = 0.0;
    if (logoImg != null) contentH += logoH;
    if (logoImg != null && para != null) contentH += textPad / 2.0;
    if (para != null) contentH += para.height;
    var y = infoT + (infoH - contentH) / 2.0;
    if (logoImg != null) {
      final logoW = logoH * logoImg.width / logoImg.height;
      cvs.drawImageRect(
        logoImg,
        ui.Rect.fromLTWH(0, 0, logoImg.width.toDouble(), logoImg.height.toDouble()),
        ui.Rect.fromLTWH(infoL + (infoW - logoW) / 2.0, y, logoW, logoH),
        ui.Paint()
          ..color = ui.Color.fromARGB((config.logoOpacity * 255).round().clamp(0, 255), 255, 255, 255),
      );
      y += logoH;
      if (para != null) y += textPad / 2.0;
    }
    if (para != null) cvs.drawParagraph(para, ui.Offset(infoL + textPad, y));
  }
}
