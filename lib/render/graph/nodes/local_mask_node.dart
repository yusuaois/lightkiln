part of '../render_graph.dart';

/// autoMask 引导图：从局部调整阶段的输入（裁剪之后）读回，长边不超过 512
class _AutoMaskGuide {
  final Uint8List bytes;
  final int width;
  final int height;
  final int epoch;
  const _AutoMaskGuide(this.bytes, this.width, this.height, this.epoch);
}

/// 一个局部调整（线性 / 径向渐变，或画笔蒙版：笔画 + SAM / 智能选区栅格）
final class LocalMaskNode extends RenderNode {
  final LocalAdjustment local;
  const LocalMaskNode(this.local);

  // 非画笔蒙版绑定的 1x1 占位
  static ui.Image? _dummyMask;

  @override
  String get id => 'local:${local.id}';
  @override
  NodeKind get kind => NodeKind.localMask;
  @override
  int get fp => local.hashCode;
  @override
  Set<ShaderId> get shaders => const {ShaderId.localMask};

  @override
  Future<ui.Image> run(NodeContext ctx, ui.Image input) async {
    final shape = local.mask;
    ui.Image maskTex;
    bool maskTexOwned;

    if (shape is BrushMask) {
      final guide = needsGuide ? await _guideFor(ctx) : null;
      final caches = ctx.caches;
      if (caches != null) {
        maskTex = await caches.brushMasks.getOrRasterize(
          local.id,
          shape,
          input.width,
          input.height,
          guideBytes: guide?.bytes,
          guideWidth: guide?.width ?? input.width,
          guideHeight: guide?.height ?? input.height,
          guideEpoch: guide?.epoch ?? 0,
          allowStaleGuide: ctx.interactive,
          geometry: ctx.geometry,
        );
        maskTexOwned = false;
      } else {
        maskTex = await rasterizeBrushMask(
          shape,
          input.width,
          input.height,
          guideBytes: guide?.bytes,
          guideWidth: guide?.width ?? input.width,
          guideHeight: guide?.height ?? input.height,
          geometry: ctx.geometry,
        );
        maskTexOwned = true;
      }
    } else {
      maskTex = await _getDummyMask();
      maskTexOwned = false;
    }

    try {
      final w = input.width;
      final h = input.height;
      return await runSingleShaderPass(
        shader: ctx.shaders.shader(ShaderId.localMask),
        outputWidth: w,
        outputHeight: h,
        samplers: [input, maskTex],
        setUniforms: (s) => _setMaskUniforms(s, w.toDouble(), h.toDouble()),
      );
    } finally {
      if (maskTexOwned) maskTex.dispose();
    }
  }

  /// 同一次渲染里的 autoMask 局部调整共用一份 guide（[NodeContext.enterMaskStage] 读回）
  static Future<_AutoMaskGuide> _guideFor(NodeContext ctx) => ctx._guide!;

  /// 文档里是否有 autoMask 笔画（需要 guide）
  bool get needsGuide {
    final m = local.mask;
    return m is BrushMask && m.strokes.any((s) => s.autoMask);
  }

  static Future<_AutoMaskGuide> _readGuide(ui.Image src, int epoch) async {
    const kMaxGuideEdge = 512;
    final longestSide = math.max(src.width, src.height);
    final readSrc = longestSide <= kMaxGuideEdge
        ? src
        : await _downscaleForGuide(src, kMaxGuideEdge);
    try {
      final bd = await readSrc.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (bd == null) throw StateError('autoMask guide readback failed');
      return _AutoMaskGuide(
        bd.buffer.asUint8List(),
        readSrc.width,
        readSrc.height,
        epoch,
      );
    } finally {
      if (!identical(readSrc, src)) readSrc.dispose();
    }
  }

  /// 降采样到最长边不超过 [maxEdge]，用于引导图快速回读
  static Future<ui.Image> _downscaleForGuide(ui.Image src, int maxEdge) async {
    final s = maxEdge / math.max(src.width, src.height);
    final tw = (src.width * s).round();
    final th = (src.height * s).round();
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawImageRect(
      src,
      ui.Rect.fromLTWH(0, 0, src.width.toDouble(), src.height.toDouble()),
      ui.Rect.fromLTWH(0, 0, tw.toDouble(), th.toDouble()),
      ui.Paint()..filterQuality = ui.FilterQuality.low,
    );
    final pic = recorder.endRecording();
    try {
      return await rasterizePass(pic, tw, th);
    } finally {
      pic.dispose();
    }
  }

  static Future<ui.Image> _getDummyMask() async {
    if (_dummyMask != null) return _dummyMask!;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawRect(
      const ui.Rect.fromLTWH(0, 0, 1, 1),
      ui.Paint()..color = const ui.Color(0xFF000000),
    );
    final pic = recorder.endRecording();
    _dummyMask = await rasterizePass(pic, 1, 1);
    pic.dispose();
    return _dummyMask!;
  }

  void _setMaskUniforms(ui.FragmentShader shader, double resW, double resH) {
    int i = 0;

    // uResolution (vec2)
    shader.setFloat(i++, resW);
    shader.setFloat(i++, resH);

    final mask = local.mask;

    // uMaskType: 0=linear, 1=radial, 2=brush
    final double maskType;
    if (mask is LinearGradientMask) {
      maskType = 0.0;
    } else if (mask is RadialGradientMask) {
      maskType = 1.0;
    } else {
      maskType = 2.0;
    }
    shader.setFloat(i++, maskType);

    // Linear params
    if (mask is LinearGradientMask) {
      shader.setFloat(i++, mask.startX);
      shader.setFloat(i++, mask.startY);
      shader.setFloat(i++, mask.endX);
      shader.setFloat(i++, mask.endY);
    } else {
      shader.setFloat(i++, 0.0);
      shader.setFloat(i++, 0.0);
      shader.setFloat(i++, 0.0);
      shader.setFloat(i++, 0.0);
    }

    // Radial params
    if (mask is RadialGradientMask) {
      shader.setFloat(i++, mask.centerX);
      shader.setFloat(i++, mask.centerY);
      shader.setFloat(i++, mask.radiusX);
      shader.setFloat(i++, mask.radiusY);
      shader.setFloat(i++, mask.rotation);
      shader.setFloat(i++, mask.feather);
      shader.setFloat(i++, mask.inverted ? 1.0 : 0.0);
    } else {
      shader.setFloat(i++, 0.5);
      shader.setFloat(i++, 0.5);
      shader.setFloat(i++, 0.5);
      shader.setFloat(i++, 0.5);
      shader.setFloat(i++, 0.0);
      shader.setFloat(i++, 0.5);
      shader.setFloat(i++, 0.0);
    }

    // Local params
    final p = local.params;
    shader.setFloat(i++, p.exposure);
    shader.setFloat(i++, p.contrast);
    shader.setFloat(i++, p.highlights);
    shader.setFloat(i++, p.shadows);
    shader.setFloat(i++, p.whites);
    shader.setFloat(i++, p.blacks);
    shader.setFloat(i++, p.temperatureShift.toDouble());
    shader.setFloat(i++, p.tint);
    shader.setFloat(i++, p.saturation);
    shader.setFloat(i++, p.vibrance);

    // Debug: 确保 mask uniform 总数与 shader 定义一致（24 个 float）
    assert(i == 24, 'Mask uniform count mismatch: expected 24, got $i');
  }
}
