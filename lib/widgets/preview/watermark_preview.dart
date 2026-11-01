import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import '../../core/theme/app_colors.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/adjustment_params.dart';
import '../../core/models/watermark_config.dart';
import '../../native/raw_bridge.dart';
import '../../utils/image_loader_util.dart';
import '../../render/watermark_geometry.dart';
import '../../core/geometry/geometry_chain.dart';
import '../../core/models/geometry_adapter.dart';
import '../../render/graph/purpose_table.dart';
import '../../render/graph/render_executor.dart';
import '../../render/graph/shader_registry.dart';
import '../../services/watermark/watermark_logo_loader.dart';
import '../../state/providers.dart';
import 'multi_pass_preview.dart';

/// 水印边框预览组件
///
/// 使用 [WatermarkGeometry] 统一布局模型 + [FittedBox] 锁死比例：
/// - 内部画布为固定参考尺寸（由 geometry 决定），不随窗口拉伸改变排版
/// - [FittedBox] 将整块画布等比缩放适配 UI 容器
///
/// Layer 0: 背景（纯色 / 图片 / 模糊原图）
/// Layer 1: Logo + EXIF 信息
/// Layer 2: 清晰调色原图
class WatermarkPreview extends ConsumerWidget {
  final DecodedImageState state;
  final AdjustmentParams params;

  const WatermarkPreview({super.key, required this.state, required this.params});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final config = ref.watch(watermarkConfigProvider);

    final srcW = state.uiImage.width;
    final srcH = state.uiImage.height;
    final cropAspect = params.crop.outAspectFor(
      srcW.toDouble(),
      srcH.toDouble(),
    );
    final hasLogo = watermarkHasLogo(config);
    final exifStr = resolveWatermarkExif(config, state.metadata);
    final showExif = watermarkShowExif(config, exifText: exifStr);

    final geometry = WatermarkGeometry.compute(
      imageAspectRatio: cropAspect,
      config: config,
      hasLogo: hasLogo,
      showExif: showExif,
    );

    final textColor = config.colorMode == WatermarkColorMode.light
        ? AppColors.textPrimary
        : Colors.black;

    final shaders = ref.watch(shaderRegistryProvider).value;
    if (shaders == null) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }

    return _WatermarkCanvas(
      geometry: geometry,
      config: config,
      textColor: textColor,
      imageLayer: _ComplexImageLayer(
        shaders: shaders,
        sourceImage: state.uiImage,
        params: params,
        geometry: geometry,
      ),
      backgroundLayer: _buildBackground(config, geometry, shaders),
      infoLayer: _InfoLayer(
        metadata: state.metadata,
        config: config,
        geometry: geometry,
        textColor: textColor,
        exifText: exifStr,
      ),
    );
  }

  // ── 背景层构建 ──

  Widget? _buildBackground(
    WatermarkConfig config,
    WatermarkGeometry geometry,
    ShaderRegistry shaders,
  ) {
    switch (config.backgroundType) {
      case BackgroundType.solidColor:
        return null; // 由 Container color 处理
      case BackgroundType.blurredOriginal:
        return _BlurredBackgroundLayer(
          shaders: shaders,
          image: state.uiImage,
          params: params,
          blurSigma: config.blurRadius,
          canvasSize: geometry.canvasSize,
        );
      case BackgroundType.image:
        if (config.customBackgroundPath != null) {
          return _CustomImageBackground(filename: config.customBackgroundPath!);
        }
        return null;
    }
  }
}

// ──────────────────────────────────────────────────────────────
// 画布容器：FittedBox + 绝对定位 Stack
// ──────────────────────────────────────────────────────────────

class _WatermarkCanvas extends StatelessWidget {
  final WatermarkGeometry geometry;
  final WatermarkConfig config;
  final Color textColor;
  final Widget imageLayer;
  final Widget? backgroundLayer;
  final Widget? infoLayer;

  const _WatermarkCanvas({
    required this.geometry,
    required this.config,
    required this.textColor,
    required this.imageLayer,
    this.backgroundLayer,
    this.infoLayer,
  });

  @override
  Widget build(BuildContext context) {
    final shadowColor = Colors.black.withValues(
      alpha: config.shadowIntensity * 0.6,
    );
    final showShadow = config.shadowIntensity > 0.001;

    return FittedBox(
      fit: BoxFit.contain,
      child: Container(
        width: geometry.canvasSize.width,
        height: geometry.canvasSize.height,
        color: config.backgroundType == BackgroundType.solidColor
            ? config.backgroundColor
            : Colors.black,
        child: Stack(
          clipBehavior: Clip.hardEdge,
          children: _buildStackChildren(shadowColor, showShadow),
        ),
      ),
    );
  }

  List<Widget> _buildStackChildren(Color shadowColor, bool showShadow) {
    return [
      if (backgroundLayer != null) Positioned.fill(child: backgroundLayer!),
      if (infoLayer != null && geometry.infoBehindImage)
        _buildInfoLayer(behind: true)!,
      _buildImageLayerShadow(shadowColor, showShadow),
      if (infoLayer != null && !geometry.infoBehindImage)
        _buildInfoLayer(behind: false)!,
    ];
  }

  Widget? _buildInfoLayer({required bool behind}) {
    if (infoLayer == null) return null;
    if (geometry.infoBehindImage != behind) return null;
    return Positioned(
      left: geometry.infoRect.left,
      top: geometry.infoRect.top,
      width: geometry.infoRect.width,
      height: geometry.infoRect.height,
      child: infoLayer!,
    );
  }

  Widget _buildImageLayerShadow(Color shadowColor, bool showShadow) {
    return Positioned(
      left: geometry.imageRect.left,
      top: geometry.imageRect.top,
      width: geometry.imageRect.width,
      height: geometry.imageRect.height,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(geometry.cornerRadius),
          boxShadow: showShadow
              ? [
                  BoxShadow(
                    color: shadowColor,
                    blurRadius: geometry.shadowBlur,
                    offset: Offset(0, geometry.shadowOffsetY),
                  ),
                ]
              : null,
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(geometry.cornerRadius),
          child: imageLayer,
        ),
      ),
    );
  }
}

// ──────────────────────────────────────────────────────────────
// Layer 2: MultiPassPreview
// ──────────────────────────────────────────────────────────────

class _ComplexImageLayer extends ConsumerWidget {
  final ShaderRegistry shaders;
  final ui.Image sourceImage;
  final AdjustmentParams params;
  final WatermarkGeometry geometry;

  const _ComplexImageLayer({
    required this.shaders,
    required this.sourceImage,
    required this.params,
    required this.geometry,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isVertical = MediaQuery.of(context).size.shortestSide < 600;
    final previewQ = ref.watch(previewQualityProvider);
    final (idle, dragging) = previewQ.edges(isVertical: isVertical);

    // 覆盖 idle/dragging 分辨率：以 geometry 中图片槽的较长边为准
    final slotLongest = math
        .max(geometry.imageRect.width, geometry.imageRect.height)
        .ceil();

    return SizedBox.fromSize(
      size: geometry.imageRect.size,
      child: MultiPassPreview(
        shaders: shaders,
        sourceImage: sourceImage,
        params: params,
        idleMaxEdge: slotLongest,
        draggingMaxEdge: (slotLongest * 0.5).ceil().clamp(200, dragging),
      ),
    );
  }
}

// ──────────────────────────────────────────────────────────────
// Layer 0: 模糊原图背景
// ──────────────────────────────────────────────────────────────

/// 背景：与导出相同，取完整管线的结果（裁剪后、全部 pass）降采样再模糊。
/// 以前这里直接在 CustomPainter 里画 develop shader（未裁剪、只有 develop），与导出不一致
class _BlurredBackgroundLayer extends ConsumerStatefulWidget {
  final ShaderRegistry shaders;
  final ui.Image image;
  final AdjustmentParams params;
  final double blurSigma;
  final Size canvasSize;

  const _BlurredBackgroundLayer({
    required this.shaders,
    required this.image,
    required this.params,
    required this.blurSigma,
    required this.canvasSize,
  });

  @override
  ConsumerState<_BlurredBackgroundLayer> createState() =>
      _BlurredBackgroundLayerState();
}

class _BlurredBackgroundLayerState
    extends ConsumerState<_BlurredBackgroundLayer> {
  late RenderExecutor _executor = RenderExecutor(widget.shaders);
  ui.Image? _background;
  int _gen = 0;

  @override
  void initState() {
    super.initState();
    _render();
  }

  @override
  void didUpdateWidget(_BlurredBackgroundLayer old) {
    super.didUpdateWidget(old);
    if (old.shaders != widget.shaders) {
      _executor.dispose();
      _executor = RenderExecutor(widget.shaders);
    }
    if (old.shaders != widget.shaders ||
        old.image != widget.image ||
        old.params != widget.params) {
      _render();
    }
  }

  @override
  void dispose() {
    _gen++;
    _background?.dispose();
    _executor.dispose();
    super.dispose();
  }

  Future<void> _render() async {
    final gen = ++_gen;
    final isDragging = ref.read(isUserDraggingSliderProvider);
    try {
      final r = await _executor.render(
        RenderRequest(
          document: widget.params,
          purpose: Purpose.thumbnail,
          source: widget.image,
          lod: RenderLod.maxEdge(isDragging ? 64 : 256),
        ),
      );
      if (!mounted || gen != _gen) {
        r.dispose();
        return;
      }
      final old = _background;
      setState(() => _background = r.image);
      old?.dispose();
    } catch (e) {
      debugPrint('[WatermarkPreview] background render failed: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(isUserDraggingSliderProvider, (prev, next) {
      if (prev != next) _render();
    });
    final isDragging = ref.watch(isUserDraggingSliderProvider);
    final bg = _background;
    if (bg == null) return const SizedBox.shrink();

    // 模糊量按输出图（预览分辨率下的裁剪后尺寸）计算，与以前按源图算的量级一致
    final out = widget.params
        .geometryChain(widget.image.width, widget.image.height)
        .sizeOf(GeoSpace.output);
    final b = computeBlurParams(
      srcWidth: out.width,
      srcHeight: out.height,
      blurSigma: widget.blurSigma,
      refCanvasWidth: widget.canvasSize.width,
      refCanvasHeight: widget.canvasSize.height,
      maxThumbEdge: isDragging ? 64.0 : 256.0,
    );

    return ClipRect(
      child: ImageFiltered(
        imageFilter: ui.ImageFilter.blur(
          sigmaX: b.compensatedSigma.clamp(0.0, 50.0),
          sigmaY: b.compensatedSigma.clamp(0.0, 50.0),
        ),
        child: SizedBox(
          width: b.thumbW.toDouble(),
          height: b.thumbH.toDouble(),
          child: RawImage(image: bg, fit: BoxFit.cover),
        ),
      ),
    );
  }
}

// ──────────────────────────────────────────────────────────────
// Layer 0b: 自定义图片背景
// ──────────────────────────────────────────────────────────────

class _CustomImageBackground extends StatefulWidget {
  final String filename;
  const _CustomImageBackground({required this.filename});

  @override
  State<_CustomImageBackground> createState() => _CustomImageBackgroundState();
}

class _CustomImageBackgroundState extends State<_CustomImageBackground> {
  ui.Image? _image;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(_CustomImageBackground old) {
    super.didUpdateWidget(old);
    if (old.filename != widget.filename) {
      _image?.dispose();
      _image = null;
      _load();
    }
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final img = await loadWatermarkFileImage(widget.filename);
    if (mounted && img != null) {
      _image?.dispose();
      setState(() => _image = img);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_image == null) {
      return Container(color: AppColors.fallbackBg);
    }
    return RawImage(image: _image, fit: BoxFit.cover);
  }
}

// ──────────────────────────────────────────────────────────────
// Layer 1: Logo + EXIF 信息层
// ──────────────────────────────────────────────────────────────

class _InfoLayer extends StatelessWidget {
  final RawMetadata? metadata;
  final WatermarkConfig config;
  final WatermarkGeometry geometry;
  final Color textColor;
  final String? exifText;

  const _InfoLayer({
    required this.metadata,
    required this.config,
    required this.geometry,
    required this.textColor,
    this.exifText,
  });

  @override
  Widget build(BuildContext context) {
    if (!geometry.hasLogo && !geometry.hasExif) {
      return const SizedBox.shrink();
    }

    final exifStr = exifText;

    final fontWeight = fontWeightFromIndex(config.fontWeightIndex);
    final textStyle = TextStyle(
      fontSize: geometry.fontSize,
      fontWeight: fontWeight,
      color: textColor.withValues(alpha: config.textOpacity),
      fontFamily: config.fontFamily,
    );

    final hasLogo = watermarkHasLogo(config);

    return Padding(
      padding: EdgeInsets.all(geometry.textPad),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (hasLogo)
            Opacity(
              opacity: config.logoOpacity,
              child: _LogoImage(config: config, maxHeight: geometry.logoMaxH),
            ),
          if (hasLogo && exifStr != null)
            SizedBox(height: geometry.textPad / 2),
          if (exifStr != null)
            Text(
              exifStr,
              style: textStyle,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
        ],
      ),
    );
  }
}

// ──────────────────────────────────────────────────────────────
// Logo 图片加载组件
// ──────────────────────────────────────────────────────────────

class _LogoImage extends StatefulWidget {
  final WatermarkConfig? config;
  final double maxHeight;

  const _LogoImage({this.config, required this.maxHeight});

  @override
  State<_LogoImage> createState() => _LogoImageState();
}

class _LogoImageState extends State<_LogoImage> {
  ui.Image? _image;
  int _loadGen = 0; // 防止并发加载覆盖

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(_LogoImage old) {
    super.didUpdateWidget(old);
    // 仅比较影响 Logo 加载的字段，避免调整其他水印参数时重建 Logo 导致闪烁
    final a = widget.config, b = old.config;
    final changed =
        a?.logoSource != b?.logoSource ||
        a?.logoBrand != b?.logoBrand ||
        a?.customLogoPath != b?.customLogoPath ||
        a?.colorMode != b?.colorMode;
    if (changed) _load(); // 先加载新图，不立即销毁旧图
  }

  @override
  void dispose() {
    _image?.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (widget.config == null) return;
    final gen = ++_loadGen;
    final img = await WatermarkLogoLoader.load(widget.config!);
    if (!mounted || gen != _loadGen) {
      img?.dispose(); // 过期结果，丢弃
      return;
    }
    // 新图加载成功后才换掉旧图，消除中间空白帧
    final old = _image;
    _image = img;
    old?.dispose();
    setState(() {
      /* rebuild */
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_image == null) return const SizedBox.shrink();
    return RawImage(
      image: _image,
      height: widget.maxHeight,
      fit: BoxFit.contain,
      filterQuality: FilterQuality.medium,
    );
  }
}

// ──────────────────────────────────────────────────────────────
// 辅助函数
// ──────────────────────────────────────────────────────────────
