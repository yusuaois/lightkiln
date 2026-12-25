import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import '../../core/theme/app_colors.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/raw_formats.dart';
import '../../core/geometry/geometry_chain.dart';
import '../../core/geometry/preview_zoom.dart';
import '../../core/geometry/vec.dart';
import '../../core/geometry/view_transform.dart';
import '../../core/document/document.dart';
import '../../core/models/geometry_adapter.dart';
import '../../screens/folder_import_screen.dart';
import '../../services/app/user_error.dart';
import '../../state/providers.dart';
import 'color_picker_overlay.dart';
import 'crop_overlay.dart';
import 'crop_panel.dart';
import '../../render/graph/v2/doc_purposes.dart';
import '../develop/develop_misc_widgets.dart';
import '../develop/sections/local/local_mask_overlay.dart';
import '../develop/sections/local/preset_brush_section.dart';
import '../../retouch/retouch_overlay.dart';
import '../../retouch/retouch_tool_state.dart';
import 'brush_hud.dart';
import 'multi_pass_preview.dart';
import 'hi_res_tile_grid_layer.dart';
import 'live_trace_layer.dart';
import 'mask_hint_layer.dart';
import 'viewport_base_layer.dart';
import 'zoom_readout.dart';
import 'split_compare_view.dart';
import 'sr_preview_overlay.dart';
import 'watermark_preview.dart';

class PreviewArea extends ConsumerWidget {
  const PreviewArea({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final imageAsync = ref.watch(imageNotifierProvider);

    return imageAsync.when(
      loading: () {
        final prev = imageAsync.value;
        if (prev != null) {
          return _PreviewContent(key: ObjectKey(prev.uiImage), state: prev);
        }
        return const Center(child: CircularProgressIndicator(strokeWidth: 2));
      },
      error: (e, _) => _CenterMessage(
        icon: Icons.warning_amber_rounded,
        color: AppColors.semanticWarning,
        title: tr("decodeFailed"),
        // 认识的错误（不支持的压缩格式）给出「文件名 + 原因」，其余的原样显示
        body: userErrorText(e, path: ref.watch(activeFilePathProvider)),
      ),
      data: (state) {
        if (state == null) return _buildEmpty(context, ref);
        return _PreviewContent(key: ObjectKey(state.uiImage), state: state);
      },
    );
  }

  Widget _buildEmpty(BuildContext context, WidgetRef ref) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.photo_library_outlined,
            size: 64,
            color: AppColors.disabledText,
          ),
          const SizedBox(height: 20),
          FilledButton.icon(
            onPressed: () async {
              if (Platform.isAndroid) {
                final navigator = Navigator.of(context);
                final notifier = ref.read(shotsNotifierProvider.notifier);
                final paths = await openFolderImport(navigator);
                if (paths != null && paths.isNotEmpty) {
                  notifier.addFiles(paths);
                }
              } else {
                final notifier = ref.read(shotsNotifierProvider.notifier);
                final result = await FilePicker.pickFiles();
                if (result == null || result.files.isEmpty) return;
                final paths = result.files
                    .map((f) => f.path)
                    .whereType<String>()
                    .toList();
                if (paths.isNotEmpty) {
                  notifier.addFiles(paths);
                }
              }
            },
            icon: Icon(
              Platform.isAndroid
                  ? Icons.folder_copy_outlined
                  : Icons.folder_open,
            ),
            label: Text(
              Platform.isAndroid ? tr("folderImport") : tr("imageChoose"),
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: MediaQuery.of(context).size.width * 0.8,
            child: _FormatMarquee(text: RawFormats.displayList),
          ),
        ],
      ),
    );
  }
}

// _PreviewContent — 图片内容渲染控件
class _PreviewContent extends ConsumerStatefulWidget {
  final DecodedImageState state;
  const _PreviewContent({super.key, required this.state});

  @override
  ConsumerState<_PreviewContent> createState() => _PreviewContentState();
}

class _PreviewContentState extends ConsumerState<_PreviewContent> {
  @override
  Widget build(BuildContext context) {
    final params = ref.watch(debouncedDocumentProvider);
    if (params == null) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    final cropEditMode = ref.watch(cropEditModeProvider);

    if (cropEditMode) {
      return _buildCropEdit(widget.state, params, ref);
    }
    final compareMode = ref.watch(compareViewModeProvider);
    if (compareMode == CompareViewMode.split) {
      return _buildSplitCompare(widget.state, params, ref);
    }
    final watermarkOn = ref.watch(
      watermarkConfigProvider.select((c) => c.enabled),
    );
    if (watermarkOn) {
      return _buildWatermarkPreview(widget.state, params, ref);
    }
    return _buildCroppedPreview(widget.state, params, ref);
  }

  Widget _buildSplitCompare(
    DecodedImageState state,
    EditDocument effective,
    WidgetRef ref,
  ) {
    final shaders = ref.watch(shaderRegistryProvider).value;
    if (shaders == null) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    // 左右对比：两边都不做方向 / 拉直 / 翻转 / 裁剪（镜头、透视保留），与原图同一画幅
    final g = effective.geometry;
    final splitParams = g.orient.isIdentity && g.crop.isFull
        ? effective
        : effective.copyWith(
            geometry: g.copyWith(orient: OrientGeometry.none, crop: CropBox.full),
          );
    return Container(
      color: Colors.black,
      child: SplitCompareView(
        image: state.uiImage,
        params: splitParams,
        shaders: shaders,
      ),
    );
  }

  Widget _buildCropEdit(
    DecodedImageState state,
    EditDocument params,
    WidgetRef ref,
  ) {
    final draft = ref.watch(cropDraftProvider);
    return Container(
      color: Colors.black,
      child: Column(
        children: [
          Expanded(
            child: LayoutBuilder(
              builder: (ctx, constraints) {
                final shaders = ref.watch(shaderRegistryProvider).value;
                if (shaders == null) {
                  return const Center(
                    child: CircularProgressIndicator(strokeWidth: 2),
                  );
                }

                // 裁剪编辑：显示整幅 oriented 图（不含裁剪框），矩阵由几何链的 O 段生成
                final chain = GeometryChain.of(params.source, draft.geometry);
                final displaySize = applyBoxFit(
                  BoxFit.contain,
                  chain.sizeOf(GeoSpace.oriented),
                  constraints.biggest,
                ).destination;
                final view = ViewTransform(
                  outputSize: chain.sizeOf(GeoSpace.oriented),
                  displaySize: displaySize,
                );
                // 子树按显示比例摆放未旋转的图：子坐标 ÷ scale → 链的像素 → oriented → 显示
                final scale = view.outputLengthToDisplay(1);
                final childSize = chain.sizeOf(GeoSpace.perspectiveCorrected) * scale;
                final matrix = view.outputToDisplayMatrix()
                  ..multiply(
                    chain.canvasMatrix(
                      from: GeoSpace.perspectiveCorrected,
                      to: GeoSpace.oriented,
                    )!,
                  )
                  ..multiply(Matrix4.diagonal3Values(1 / scale, 1 / scale, 1));
                Widget imageContent = SizedBox.fromSize(
                  size: displaySize,
                  child: ClipRect(
                    child: Transform(
                      transform: matrix,
                      child: OverflowBox(
                        minWidth: childSize.width,
                        maxWidth: childSize.width,
                        minHeight: childSize.height,
                        maxHeight: childSize.height,
                        alignment: Alignment.topLeft,
                        child: SizedBox(
                          width: childSize.width,
                          height: childSize.height,
                          // 裁剪编辑：渲染去掉整个 crop 的文档（镜头、透视照常），
                          // 方向 / 拉直 / 翻转由上面的显示矩阵完成，裁剪框由 CropOverlay 画
                          child: MultiPassPreview(
                            shaders: shaders,
                            sourceImage: state.uiImage,
                            document: params,
                            purpose: DocPurpose.cropEditor,
                            idleMaxEdge: 2400,
                            draggingMaxEdge: 800,
                          ),
                        ),
                      ),
                    ),
                  ),
                );
                imageContent = _wrapPreviewContent(
                  ref,
                  imageContent,
                  displaySize,
                  state,
                  params,
                  // 裁剪编辑显示的是另一幅画面（没有裁剪的整幅）：缩放和平移不与主预览共用
                  viewKey: ('crop', state.path),
                  // 裁剪框画在外面、不跟着缩放：裁剪编辑时画面固定在适应窗口
                  zoomEnabled: false,
                );
                return Stack(
                  alignment: Alignment.center,
                  children: [
                    imageContent,
                    SizedBox.fromSize(
                      size: displaySize,
                      child: CropOverlay(imageDisplaySize: displaySize),
                    ),
                  ],
                );
              },
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(8, 4, 8, 8),
            child: CropPanel(),
          ),
        ],
      ),
    );
  }

  Widget _buildCroppedPreview(
    DecodedImageState state,
    EditDocument params,
    WidgetRef ref,
  ) {
    final shaders = ref.watch(shaderRegistryProvider).value;
    if (shaders == null) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    return LayoutBuilder(
      builder: (ctx, constraints) {
        final isVertical = MediaQuery.of(ctx).size.shortestSide < 600;
        final previewQ = ref.watch(previewQualityProvider);
        final (idle, dragging) = previewQ.edges(isVertical: isVertical);
        final box = applyBoxFit(
          BoxFit.contain,
          params.chain.sizeOf(GeoSpace.output),
          constraints.biggest,
        ).destination;
        // 主预览由 ViewportRenderNotifier 渲染：它按 displaySize 选层级、按视口选 tile（build 期间改 provider 会
        // 重入，故 microtask 延迟）
        final viewport = constraints.biggest;
        final edges = (idle: idle, dragging: dragging, matchScreen: previewQ != PreviewQuality.low);
        Future.microtask(() {
          ref.read(previewEdgesProvider.notifier).set(edges);
          ref.read(hiResDisplaySizeProvider.notifier).set(box);
          // 只渲染视口里看得见的 tile
          ref.read(hiResViewportSizeProvider.notifier).set(viewport);
        });
        final out = params.chain.sizeOf(GeoSpace.output);
        return _wrapPreviewContent(
          ref,
          SizedBox.fromSize(size: box, child: const ViewportBaseLayer()),
          box,
          state,
          params,
          // 同一张照片、同样的输出尺寸：同一个画面（缩放和平移跟着它，见 PreviewZoomView）
          viewKey: ('view', state.path, out.width, out.height),
          enableHiResTiles: true,
          viewportSize: constraints.biggest,
          outputSize: out,
        );
      },
    );
  }

  Widget _buildWatermarkPreview(
    DecodedImageState state,
    EditDocument params,
    WidgetRef ref,
  ) {
    return Container(
      color: Colors.black,
      child: Center(
        child: WatermarkPreview(state: state, params: params),
      ),
    );
  }

  Widget? _wrapColorPicker(
    WidgetRef ref,
    Widget content,
    Size displaySize,
    DecodedImageState state,
    EditDocument params,
  ) {
    final pickerOn = ref.watch(colorPickerModeProvider);
    if (!pickerOn) return null;
    final shaders = ref.watch(shaderRegistryProvider).value;
    if (shaders == null) {
      return Container(
        color: Colors.black,
        child: Center(child: content),
      );
    }
    return Container(
      color: Colors.black,
      child: Center(
        child: SizedBox.fromSize(
          size: displaySize,
          child: Stack(
            children: [
              Positioned.fill(child: content),
              Positioned.fill(
                child: ColorPickerOverlay(
                  shaders: shaders,
                  sourceImage: state.uiImage,
                  params: params,
                  displaySize: displaySize,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _withViewportReadout(
    WidgetRef ref,
    Widget zoomableView,
    Size displaySize,
  ) {
    final colorPickerOn = ref.watch(colorPickerModeProvider);
    if (!colorPickerOn) return zoomableView;

    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = Size(constraints.maxWidth, constraints.maxHeight);
        final picked = ref.watch(pickedColorProvider);
        return Stack(
          children: [
            Positioned.fill(child: zoomableView),
            if (picked != null)
              _buildViewportReadout(ref, picked, displaySize, viewport),
          ],
        );
      },
    );
  }

  Widget _buildViewportReadout(
    WidgetRef ref,
    PickedColor picked,
    Size displaySize,
    Size viewport,
  ) {
    final matrix = ref.watch(viewportTransformProvider);
    const readoutW = 140.0;
    const readoutH = 56.0;
    const gap = 16.0;

    final vp = ViewTransform.normalized(
      displaySize: displaySize,
      viewerMatrix: matrix,
      viewportSize: viewport,
    ).outputToScreen(Vec2(picked.nx, picked.ny));

    final rightOk = vp.dx + gap + readoutW <= viewport.width;
    final topOk = vp.dy - gap - readoutH >= 0;

    final left = (rightOk ? vp.dx + gap : vp.dx - gap - readoutW).clamp(
      0.0,
      viewport.width - readoutW,
    );
    final top = (topOk ? vp.dy - gap - readoutH : vp.dy + gap).clamp(
      0.0,
      viewport.height - readoutH,
    );

    return Positioned(
      left: left,
      top: top,
      child: _ColorReadout(picked: picked),
    );
  }

  Widget _wrapPreviewContent(
    WidgetRef ref,
    Widget content,
    Size displaySize,
    DecodedImageState state,
    EditDocument params, {
    required Object viewKey,
    bool enableHiResTiles = false,
    bool zoomEnabled = true,
    Size? viewportSize,
    Size? outputSize,
  }) {
    // 高清瓦片层：底图之上、画笔 overlay 之下
    if (enableHiResTiles && viewportSize != null) {
      content = SizedBox.fromSize(
        size: displaySize,
        child: Stack(
          children: [
            content,
            HiResTileGridLayer(displaySize: displaySize),
            // 蒙版提示（7d：由视口渲染）
            MaskHintLayer(displaySize: displaySize),
            // 涂抹中真实结果出不来时的笔迹（7b 第四段）
            const LiveTraceLayer(),
          ],
        ),
      );
    }

    final retouchTool = ref.watch(activeRetouchToolProvider);
    final presetBrush = ref.watch(activePresetBrushProvider);
    final overlay = ref.watch(_toolOverlayProvider);

    // 局部调整的 overlay：手柄、画笔、主体 / 智能选区、蒙版。切走时蒙版提示随之消失
    Widget result = content;
    if (overlay == _ToolOverlay.retouch && retouchTool != null) {
      result = Stack(
        fit: StackFit.expand,
        children: [
          content,
          Positioned.fill(
            child: RetouchOverlay(imageDisplaySize: displaySize, tool: retouchTool),
          ),
        ],
      );
    } else if (overlay == _ToolOverlay.presetBrush && presetBrush != null) {
      // 减淡 / 加深 / 海绵：局部调整的预设画笔，一笔落在 presetStrokePlacement 给的地方
      result = Stack(
        fit: StackFit.expand,
        children: [
          content,
          Positioned.fill(
            child: LocalMaskOverlay(
              imageDisplaySize: displaySize,
              presetPlacement: (read) => presetStrokePlacement(read, presetBrush),
              // 只显示这支预设画笔自己的项的蒙版（切到另一支时不带着上一支的）
              isPresetItem: (l) => isPresetLocal(l, presetBrush),
            ),
          ),
        ],
      );
    } else if (overlay == _ToolOverlay.local) {
      result = Stack(
        fit: StackFit.expand,
        children: [
          content,
          Positioned.fill(
            child: LocalMaskOverlay(imageDisplaySize: displaySize),
          ),
        ],
      );
    }

    // 检查是否有颜色拾取器模式
    final picker = _wrapColorPicker(
      ref,
      result,
      displaySize,
      state,
      params,
    );
    // 渲染范围延伸至黑底
    final contentChild = picker ?? result;
    final zoomableView = PreviewZoomView(
      onTapNoZoom: () => ref.read(fullscreenPreviewProvider.notifier).set(true),
      viewKey: viewKey,
      displaySize: displaySize,
      outputSize: outputSize,
      zoomEnabled: zoomEnabled,
      child: Center(
        child: SizedBox.fromSize(size: displaySize, child: contentChild),
      ),
    );
    final inner = Container(
      color: Colors.black,
      child: SizedBox.expand(
        child: _withViewportReadout(ref, zoomableView, displaySize),
      ),
    );
    // 几何不匹配时只读，顶部提示并提供「按比例重映射」
    final withBanner = Stack(
      children: [
        inner,
        const Positioned(
          top: 8,
          left: 8,
          right: 8,
          child: SourceMismatchBanner(),
        ),
      ],
    );
    return _withSrOverlay(ref, withBanner, params, displaySize, state.uiImage);
  }

  /// 超分辨率预览小窗
  Widget _withSrOverlay(
    WidgetRef ref,
    Widget child,
    EditDocument params,
    Size displaySize,
    ui.Image sourceImage,
  ) {
    if (!params.output.srEnabled || !ref.watch(srPreviewEnabledProvider)) {
      return child;
    }
    return Stack(
      children: [
        child,
        Positioned(
          right: 8,
          bottom: 8,
          child: SrPreviewOverlay(
            displaySize: displaySize,
            sourceImage: sourceImage,
          ),
        ),
      ],
    );
  }
}

class _FormatMarquee extends StatefulWidget {
  final String text;
  const _FormatMarquee({required this.text});

  @override
  State<_FormatMarquee> createState() => _FormatMarqueeState();
}

class _FormatMarqueeState extends State<_FormatMarquee>
    with SingleTickerProviderStateMixin {
  final _scroll = ScrollController();
  late final Ticker _ticker;
  double _offset = 0;
  Duration? _last;

  static const _speed = 30.0;
  static const _gap = ' · ';

  static final _style = TextStyle(
    fontSize: 11,
    color: AppColors.disabledText,
    fontFamily: 'monospace',
  );

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick)..start();
  }

  void _onTick(Duration elapsed) {
    if (!_scroll.hasClients) return;
    final max = _scroll.position.maxScrollExtent;
    if (max <= 0) {
      _last = null;
      return;
    }
    final dt = _last == null ? 0.0 : (elapsed - _last!).inMicroseconds / 1e6;
    _last = elapsed;
    _offset += _speed * dt;
    if (_offset > max) _offset -= max;
    _scroll.jumpTo(_offset);
  }

  double _measure(String s, double maxWidth) {
    final tp = TextPainter(
      text: TextSpan(text: s, style: _style),
      maxLines: 1,
      textDirection: ui.TextDirection.ltr,
    )..layout();
    return tp.width;
  }

  @override
  void dispose() {
    _ticker.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 18,
      child: LayoutBuilder(
        builder: (ctx, constraints) {
          final avail = constraints.maxWidth;
          final textW = _measure(widget.text, avail);
          final overflow = textW > avail;

          if (!overflow) {
            return Center(child: Text(widget.text, style: _style, maxLines: 1));
          }
          final doubled = '${widget.text}$_gap${widget.text}$_gap';
          return ListView(
            controller: _scroll,
            scrollDirection: Axis.horizontal,
            physics: const NeverScrollableScrollPhysics(),
            children: [Text(doubled, style: _style, maxLines: 1)],
          );
        },
      ),
    );
  }
}

class _CenterMessage extends ConsumerWidget {
  final IconData icon;
  final Color color;
  final String title;
  final String body;
  const _CenterMessage({
    required this.icon,
    required this.color,
    required this.title,
    required this.body,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildIconHeader(),
            const SizedBox(height: 8),
            _buildBodyText(),
            const SizedBox(height: 8),
            _buildOpenButton(context, ref),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Widget _buildIconHeader() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 48, color: color),
        const SizedBox(height: 16),
        Text(
          title,
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w600,
            color: color,
          ),
        ),
      ],
    );
  }

  Widget _buildBodyText() {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 600),
      child: SelectableText(
        body,
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 12,
          color: AppColors.mediumText,
          fontFamily: 'monospace',
        ),
      ),
    );
  }

  static Widget _buildOpenButton(BuildContext context, WidgetRef ref) {
    return FilledButton.icon(
      onPressed: () => _pickAndOpen(context, ref),
      icon: Icon(
        Platform.isAndroid ? Icons.folder_copy_outlined : Icons.folder_open,
      ),
      label: Text(Platform.isAndroid ? tr("folderImport") : tr("imageChoose")),
    );
  }

  static Future<void> _pickAndOpen(BuildContext context, WidgetRef ref) async {
    if (Platform.isAndroid) {
      final navigator = Navigator.of(context);
      final notifier = ref.read(shotsNotifierProvider.notifier);
      final paths = await openFolderImport(navigator);
      if (paths != null && paths.isNotEmpty) {
        notifier.addFiles(paths);
      }
    } else {
      final notifier = ref.read(shotsNotifierProvider.notifier);
      final result = await FilePicker.pickFiles();
      if (result == null || result.files.isEmpty) return;
      final paths = result.files
          .map((f) => f.path)
          .whereType<String>()
          .toList();
      if (paths.isNotEmpty) {
        notifier.addFiles(paths);
      }
    }
  }
}

/// 主预览上会画东西的 overlay
enum _ToolOverlay { retouch, presetBrush, local }

/// 画面上现在放着哪一个：修饰工具优先；预设画笔的页（减淡 / 加深、海绵……）；局部调整页上选中一个局部调整时。别的页、
/// 裁剪编辑时没有——选中的局部调整切到别的页时留着，那时画面上没有画笔。放哪个 overlay 和「画笔在手」都只看它
final _toolOverlayProvider = Provider<_ToolOverlay?>((ref) {
  if (ref.watch(cropEditModeProvider)) return null;
  if (ref.watch(activeRetouchToolProvider) != null) return _ToolOverlay.retouch;
  if (ref.watch(activePresetBrushProvider) != null) return _ToolOverlay.presetBrush;
  final onLocalPage = ref.watch(developToolProvider) == DevelopTool.local;
  return onLocalPage && ref.watch(selectedLocalIdProvider) != null ? _ToolOverlay.local : null;
});

/// 预览区的缩放和平移（InteractiveViewer）。
///
/// 缩放和平移在这个控件的控制器里，`zoomScaleProvider` / `viewportTransformProvider` 是它发布出去的值：
/// tile 按它们选层、选可见的 tile，画笔的光标和提交的半径除以它们，所以**屏幕上的变换和 provider 里的必须是
/// 同一个**。这个控件会被重建（外面以 `ObjectKey(uiImage)` 为键；开取色器、进全屏时换到树上的另一个位置），
/// 新的控制器不能自顾自从适应窗口开始而把上一个控件发布的值留在 provider 里（阶段 6 审查的收尾，第 2 项：
/// 放大后换图，屏幕是适应窗口、provider 还是 3×）。规则：
/// - **同一个画面**（[viewKey]：同一张照片、同样的输出尺寸）之内的重建——PPG → AHD 换图、开关取色器 / 全屏、
///   进出对比 / 水印预览——保留缩放和平移：从 provider 里接着用；
/// - **换了画面**（换照片、提交裁剪之后输出尺寸变了、进出裁剪编辑）：复位成适应窗口，并把新值发布出去；
/// - **预览区变了**（大小、屏幕的缩放比例）：画面在屏幕上的大小不变，正中仍是同一点（[PreviewFrame.refit]）。
///
/// 停在 1:1 的整数倍时平移取整，画面的原点落在整的物理像素上（[PreviewFrame.align]）：拖动、预览区的变化停下之后做
class PreviewZoomView extends ConsumerStatefulWidget {
  final Widget child;
  final VoidCallback onTapNoZoom; // 未缩放时单击 → 全屏

  /// 显示的是哪一个画面（照片 + 输出尺寸）：按 `==` 比较
  final Object viewKey;

  /// 画面按 BoxFit.contain 摆在视口里的显示尺寸（[child] 把它居中）
  final Size displaySize;

  /// 输出的像素尺寸：1:1、上限按它算；null 时没有百分比
  final Size? outputSize;

  /// 能不能缩放、平移（裁剪编辑不能）
  final bool zoomEnabled;

  const PreviewZoomView({
    super.key,
    required this.child,
    required this.onTapNoZoom,
    required this.viewKey,
    required this.displaySize,
    this.outputSize,
    this.zoomEnabled = true,
  });

  @override
  ConsumerState<PreviewZoomView> createState() => _PreviewZoomViewState();
}

class _PreviewZoomViewState extends ConsumerState<PreviewZoomView>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  final _tc = TransformationController();

  /// 上一次布局时的预览区
  PreviewFrame? _frame;

  /// 控制器已经按 [PreviewZoomView.viewKey] 定过初值（接着用，或者复位）。[viewKey] 变了就重新定
  bool _adopted = false;

  /// 见 [PreviewViewAnchor.base]
  Matrix4 _base = Matrix4.identity();
  PreviewFrame? _baseFrame;

  /// 正在 build 里改控制器：不同步发布（build 期间不能改 provider），由 [_adopt] 延后一拍发布
  bool _quiet = false;

  double get _scale => _tc.value.getMaxScaleOnAxis();

  // ── 锁住、停下 ──
  //
  // 松开拖动之后 InteractiveViewer 还会滑一小段：每帧把平移设成旧的绝对值，从外面停不掉。这时由别处定了变换（换了
  // 预览区、取整）就锁在那里，把惯性写进来的改回去，到画面停下、或者下一次手势、滚轮开始为止

  Matrix4? _lock;

  /// InteractiveViewer 自己可能还在改变换：从手指、鼠标的手势开始，到抬起之后惯性也停了
  bool _viewerMoving = false;

  /// 连着这么多帧没有动才算停下（松手后的第一帧惯性还没有走）
  static const _stillFrames = 3;
  late final Ticker _settle;
  int _still = 0;
  bool _moved = false;

  /// 停下之后，在整数倍时取整一次
  bool _alignWhenStill = false;

  /// 取整之后要不要当作用户定的（[_base]）：手势停下是，预览区变了不是
  bool _alignIsUser = false;

  /// 按在预览区里的指针
  final _down = <int>{};

  void _watchSettle({bool align = false, bool user = false}) {
    if (align) {
      _alignWhenStill = true;
      _alignIsUser = user;
    }
    _still = 0;
    _moved = false;
    // 还按着的时候不看，抬起时再开始
    if (_down.isEmpty && !_settle.isActive) _settle.start();
  }

  void _onSettleFrame(Duration _) {
    if (_moved) {
      _moved = false;
      _still = 0;
      return;
    }
    if (++_still < _stillFrames) return;
    _settle.stop();
    _lock = null;
    final m = _alignWhenStill && !ref.read(renderSchedulerProvider).interacting ? _aligned(_tc.value) : null;
    _alignWhenStill = false;
    if (m == null || m == _tc.value) {
      _viewerMoving = false;
      return;
    }
    // 惯性可能还没有走完（停在边界上）：[_place] 锁住，再等它过去
    _place(m, user: _alignIsUser);
    if (_viewerMoving) _watchSettle();
  }

  /// [m] 在 1:1 的整数倍时取整之后的；别的倍数原样
  Matrix4 _aligned(Matrix4 m) {
    final frame = _frame, box = context.findRenderObject();
    if (frame == null || box is! RenderBox || !box.hasSize || !frame.isWholeRatio(m.getMaxScaleOnAxis())) return m;
    return frame.align(m, box.localToGlobal(Offset.zero));
  }

  /// 把变换定在 [m]。[user]：算作用户定的（[_base]）
  void _place(Matrix4 m, {required bool user}) {
    _lock = _viewerMoving ? m : null;
    final base = _base, baseFrame = _baseFrame;
    _tc.value = m.clone();
    _base = user ? m : base;
    _baseFrame = user ? _frame : baseFrame;
    _publish();
  }

  // ── 快捷键 ──

  late final PreviewZoomTarget _target;

  /// 鼠标、笔在预览区里的位置；不在时为 null
  Offset? _pointer;

  void _onPointerAt(PointerEvent e) {
    if (e.kind != PointerDeviceKind.touch) _pointer = e.localPosition;
  }

  bool _onCommand(PreviewZoomCommand command) {
    final frame = _frame;
    if (frame == null) return false;
    // 一笔正在画、正在拖手柄或滑块：画面不动
    if (ref.read(renderSchedulerProvider).interacting) return true;
    final zoom = _scale, one = frame.oneToOne;
    final to = switch (command) {
      PreviewZoomCommand.fit => 1.0,
      // 小图的 1:1 比适应窗口还小：不动
      PreviewZoomCommand.oneToOne => one == null || one <= 1 ? zoom : one,
      PreviewZoomCommand.zoomIn => frame.stepUp(zoom),
      PreviewZoomCommand.zoomOut => frame.stepDown(zoom),
      PreviewZoomCommand.toggle => frame.toggled(zoom),
    };
    if (to == zoom) {
      // 预览区变了之后停在适应窗口的，变回来也不再放大
      if (command == PreviewZoomCommand.fit) _setView(Matrix4.identity());
      return true;
    }
    final center = frame.viewport.center(Offset.zero);
    final at = command == PreviewZoomCommand.toggle ? _pointer ?? center : center;
    // 对着照片外面的黑边时，以照片上离它最近的那一点为中心：照片的那条边不动
    _setView(_aligned(frame.zoomTo(_tc.value, to, frame.nearestOnPicture(_tc.value, at))));
    return true;
  }

  /// 用户（按键、点读数、双击）把画面定在 [m]
  void _setView(Matrix4 m) {
    if (_palmLock != null) _palmLock = m;
    if (_beforeTouches != null) _beforeTouches = m.clone();
    _place(m, user: true);
    if (_viewerMoving) _watchSettle();
    // 「双击复位」「单击进全屏」看的是放没放大
    setState(() {});
  }

  // ── 按着键（空格）或者用鼠标的中键、右键平移 ──
  //
  // 平移走 InteractiveViewer 自己的（它的识别器不筛鼠标键），这里只是让 panEnabled 为真、让画面上的东西不接

  /// 这样落下的指针：到抬起为止都是平移，中途松开键也不停
  final _panPointers = <int>{};

  bool _startsPan(PointerDownEvent e) => widget.zoomEnabled && (ref.read(previewPanHoldProvider) || _isPanButton(e));

  /// 笔的两个侧键和右键、中键是同样的位：只认鼠标。Alt + 右键拖是改画笔（[BrushResizeRegion]）
  bool _isPanButton(PointerDownEvent e) =>
      e.kind == PointerDeviceKind.mouse &&
      (e.buttons == kMiddleMouseButton || e.buttons == kSecondaryMouseButton && !ref.read(altHeldProvider));

  void _onPointerDown(PointerDownEvent e) {
    _onPointerAt(e);
    if (_startsPan(e)) setState(() => _panPointers.add(e.pointer));
    _down.add(e.pointer);
    _settle.stop();
  }

  /// 触摸板双指正在滑动：画笔在手时也平移。只让 panEnabled 为真——光标不变，画面上的东西照常接指针。
  /// 开始时有一笔正在画的不算
  bool _trackpadPan = false;

  void _onPanZoomStart(PointerPanZoomStartEvent e) {
    if (!widget.zoomEnabled || ref.read(renderSchedulerProvider).interacting) return;
    setState(() => _trackpadPan = true);
  }

  void _onPanZoomEnd(PointerPanZoomEndEvent e) {
    if (_trackpadPan) setState(() => _trackpadPan = false);
  }

  void _onPointerGone(PointerEvent e) {
    if (e is PointerUpEvent) _onPointerAt(e);
    if (_panPointers.contains(e.pointer)) setState(() => _panPointers.remove(e.pointer));
    if (!_down.remove(e.pointer) || _down.isNotEmpty) return;
    if (_alignWhenStill || _viewerMoving) _watchSettle();
  }

  void _onInteractionStart(ScaleStartDetails d) {
    _lock = null;
    _alignWhenStill = false;
    // 滚轮不停掉惯性，也没有指针
    if (d.pointerCount == 0) return;
    _settle.stop();
    _viewerMoving = true;
  }

  void _onInteractionEnd(ScaleEndDetails d) {
    // 「双击复位」「单击进全屏」看的是放没放大
    setState(() {});
    if (_viewerMoving) _watchSettle(align: true, user: true);
  }

  // ── 先落的手掌（触控笔模式、画笔工具激活时）──
  //
  // 手掌比笔先落下时是触摸，带着画面平移 / 缩放（笔在附近时系统才挡掉触摸）。笔的事件（悬停、落下……）一出现：停掉
  // 平移 / 缩放，把这几个触摸指针落下以来造成的变换退回去；这些指针全部抬起、并且 [kPalmQuiet] 没有笔的事件之后恢复。
  // 听的是指针路由的全局路由（只在这时登记）：画面上的 overlay、tile 都在这个控件下面，触摸按落点是否在这个控件上算

  /// 恢复之前要多久没有笔的事件
  static const kPalmQuiet = Duration(milliseconds: 300);

  bool _palmRoute = false;

  /// 落在画面上、还按着的触摸指针
  final _touches = <int>{};

  /// 第一个触摸指针落下时的变换
  Matrix4? _beforeTouches;

  /// 停掉了平移 / 缩放：变换锁在 [_palmLock]（停掉之前已经交出去的移动也不再改它）
  bool _palm = false;
  Matrix4? _palmLock;

  /// [kPalmQuiet] 里没有笔的事件了
  bool _penQuiet = false;
  Timer? _penQuietTimer;

  @override
  void initState() {
    super.initState();
    _settle = createTicker(_onSettleFrame);
    _tc.addListener(_onZoomChanged);
    _target = ref.read(previewZoomTargetProvider);
    if (widget.zoomEnabled) _target.attach(_onCommand);
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didUpdateWidget(PreviewZoomView old) {
    super.didUpdateWidget(old);
    if (old.zoomEnabled != widget.zoomEnabled) {
      widget.zoomEnabled ? _target.attach(_onCommand) : _target.detach(_onCommand);
    }
    if (old.viewKey != widget.viewKey) {
      _adopted = false;
      _palmReset();
    }
  }

  /// 登记 / 撤掉手掌的全局路由（build 里按「触控笔模式、画笔工具激活」调用）
  void _syncPalmRoute(bool on) {
    if (on == _palmRoute) return;
    _palmRoute = on;
    final router = GestureBinding.instance.pointerRouter;
    if (on) {
      router.addGlobalRoute(_onPalmPointer);
    } else {
      router.removeGlobalRoute(_onPalmPointer);
      _palmReset();
    }
  }

  /// 回到没有手掌的状态（不 setState：build 里、换画面时、应用离开时调用，由调用方决定要不要重建）
  void _palmReset() {
    _touches.clear();
    _beforeTouches = null;
    _palm = false;
    _palmLock = null;
    _penQuietTimer?.cancel();
    _penQuietTimer = null;
  }

  bool _onThis(Offset global) {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return false;
    return (Offset.zero & box.size).contains(box.globalToLocal(global));
  }

  void _onPalmPointer(PointerEvent e) {
    if (!mounted) return;
    if (e.kind == PointerDeviceKind.stylus || e.kind == PointerDeviceKind.invertedStylus) {
      _penSeen();
      return;
    }
    if (e.kind != PointerDeviceKind.touch) return;
    if (e is PointerDownEvent) {
      if (!_onThis(e.position)) return;
      if (_touches.isEmpty) _beforeTouches = _tc.value.clone();
      _touches.add(e.pointer);
    } else if (e is PointerUpEvent || e is PointerCancelEvent) {
      if (_touches.remove(e.pointer) && _touches.isEmpty) {
        _beforeTouches = null;
        _palmMaybeRelease();
      }
    }
  }

  void _penSeen() {
    _penQuiet = false;
    _penQuietTimer?.cancel();
    _penQuietTimer = Timer(kPalmQuiet, () {
      _penQuietTimer = null;
      _penQuiet = true;
      _palmMaybeRelease();
    });
    if (_palm || _touches.isEmpty) return;
    // 手掌先落：停掉平移 / 缩放，退回它造成的变换
    final back = _beforeTouches ?? _tc.value.clone();
    _palmLock = back;
    setState(() => _palm = true);
    if (_tc.value != back) _tc.value = back.clone();
  }

  void _palmMaybeRelease() {
    if (!_palm || _touches.isNotEmpty || !_penQuiet || !mounted) return;
    _palmLock = null;
    setState(() => _palm = false);
  }

  /// 应用离开（失去焦点、进后台）：还按着的触摸指针可能再也等不到抬起，手掌的状态清掉
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) return;
    _down.clear();
    if (_panPointers.isNotEmpty) setState(_panPointers.clear);
    if (_trackpadPan) setState(() => _trackpadPan = false);
    if (!_palm && _touches.isEmpty) return;
    final wasPalm = _palm;
    _palmReset();
    if (wasPalm && mounted) setState(() {});
  }

  /// 布局时（知道了预览区的大小）给控制器定值：provider 里的变换是这个画面的就接着用，预览区变了就换算，不是这个
  /// 画面的就复位
  void _adopt(Size viewport) {
    final frame = PreviewFrame(
      viewport: viewport,
      display: widget.displaySize,
      output: widget.outputSize,
      // 与 ViewportRenderNotifier 选层用的是同一个值
      dpr: ui.PlatformDispatcher.instance.views.first.devicePixelRatio,
    );
    if (_adopted && frame == _frame) return;
    _adopted = true;
    _frame = frame;
    final anchor = ref.read(viewportTransformProvider.notifier).anchor;
    final Matrix4 m;
    _lock = null;
    if (anchor == null || anchor.owner != widget.viewKey) {
      _alignWhenStill = false;
      m = Matrix4.identity();
      _base = m.clone();
      _baseFrame = frame;
    } else {
      _base = anchor.base;
      _baseFrame = anchor.baseFrame;
      if (anchor.frame == frame) {
        m = ref.read(viewportTransformProvider);
      } else {
        m = frame.refit(anchor.base, anchor.baseFrame);
        // 手指还按着时不锁：下一次移动按画面上的那一点接着拖
        if (_viewerMoving && _down.isEmpty) _lock = m;
        if (_palmLock != null) _palmLock = m;
        if (_beforeTouches != null) _beforeTouches = m.clone();
        // 取整要知道预览区在屏幕上的位置，布局时还不知道；连着变的时候等它停下
        _watchSettle(align: true);
        _moved = true;
      }
    }
    if (_tc.value != m) {
      _quiet = true;
      _tc.value = m;
      _quiet = false;
    }
    Future.microtask(() {
      if (mounted) _publish();
    });
  }

  void _onZoomChanged() {
    _moved = true;
    // 手掌停掉平移 / 缩放之后，这一帧重建之前已经交给 InteractiveViewer 的移动还会改变换：改回去。惯性同样（[_lock]）
    final lock = _palmLock ?? _lock;
    if (lock != null && _tc.value != lock) {
      _tc.value = lock.clone();
      return;
    }
    if (_quiet) return;
    _base = _tc.value.clone();
    _baseFrame = _frame;
    _publish();
  }

  /// 把控制器现在的值发布出去，并记下它是哪一个画面的。值没变时不动 provider（重建之后接着用同一个
  /// 变换时，不让监听的人以为视口变了）
  void _publish() {
    final notifier = ref.read(viewportTransformProvider.notifier);
    final frame = _frame, baseFrame = _baseFrame;
    if (frame != null && baseFrame != null) {
      notifier.anchor = PreviewViewAnchor(widget.viewKey, frame, _base, baseFrame);
    }
    final scale = _scale;
    if (ref.read(zoomScaleProvider) != scale) ref.read(zoomScaleProvider.notifier).set(scale);
    if (ref.read(viewportTransformProvider) != _tc.value) notifier.set(_tc.value.clone());
  }

  void _reset() => _setView(Matrix4.identity());

  /// 点了左下角的缩放读数
  bool _onReadoutTap() {
    if (ref.read(renderSchedulerProvider).interacting) return false;
    _reset();
    return true;
  }

  /// 笔在用的时候，手指碰到读数多半是手掌
  bool _readoutAccepts(PointerDeviceKind kind) =>
      kind != PointerDeviceKind.touch || !(_palm || _penQuietTimer != null);

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _target.detach(_onCommand);
    if (_palmRoute) GestureBinding.instance.pointerRouter.removeGlobalRoute(_onPalmPointer);
    _penQuietTimer?.cancel();
    _settle.dispose();
    _tc.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final stylusMode = ref.watch(stylusModeProvider.select((s) => s.enabled));
    // 画面上放着会画东西的 overlay 时，单指、鼠标左键不平移（双指缩放照常）；触控笔模式下手指不画，单指照常平移
    final brushTool = ref.watch(_toolOverlayProvider) != null;
    _syncPalmRoute(stylusMode && brushTool);
    // 换到缩放比例不同的显示器时重算（[_adopt]）
    MediaQuery.maybeDevicePixelRatioOf(context);
    final panHold = ref.watch(previewPanHoldProvider);
    final panning = panHold || _panPointers.isNotEmpty;
    return MouseRegion(
      // 指针没有动、预览自己换了一个（进出全屏）时也知道它在哪里
      onEnter: _onPointerAt,
      onExit: (_) => _pointer = null,
      // Windows 上没有抓手的光标，会显示成普通箭头
      cursor: !panning
          ? MouseCursor.defer
          : defaultTargetPlatform == TargetPlatform.windows
          ? SystemMouseCursors.move
          : SystemMouseCursors.grab,
      child: _buildViewer(
        stylusMode: stylusMode,
        brushTool: brushTool,
        panHold: panHold,
        panning: panning,
        fullscreen: ref.watch(fullscreenPreviewProvider),
      ),
    );
  }

  Widget _buildViewer({
    required bool stylusMode,
    required bool brushTool,
    required bool panHold,
    required bool panning,
    required bool fullscreen,
  }) {
    return LayoutBuilder(
      builder: (context, constraints) {
        _adopt(constraints.biggest);
        final viewer = Listener(
          onPointerHover: _onPointerAt,
          onPointerMove: _onPointerAt,
          onPointerDown: _onPointerDown,
          onPointerUp: _onPointerGone,
          onPointerCancel: _onPointerGone,
          onPointerPanZoomStart: _onPanZoomStart,
          onPointerPanZoomEnd: _onPanZoomEnd,
          child: GestureDetector(
            onDoubleTap: _scale > kFitZoomTolerance && !panHold ? _reset : null, // 放大状态双击复位
            // 未放大进全屏；触控笔模式下画笔工具激活时手指单击不进（先落的手掌轻碰一下与单击分不开）
            onTap: _scale <= kFitZoomTolerance && !panHold && !(stylusMode && brushTool) ? widget.onTapNoZoom : null,
            child: InteractiveViewer(
              transformationController: _tc,
              minScale: 1,
              maxScale: _frame!.maxZoom,
              panEnabled: widget.zoomEnabled && !_palm && (stylusMode || !brushTool || panning || _trackpadPan),
              scaleEnabled: widget.zoomEnabled && !_palm,
              clipBehavior: Clip.hardEdge,
              onInteractionStart: _onInteractionStart,
              onInteractionEnd: _onInteractionEnd,
              // 一直包着：按下时才包上的话下面整棵子树会重建，正在画的一笔就没了
              child: IgnorePointer(ignoring: panning, child: widget.child),
            ),
          ),
        );
        // 全屏时让开系统的边；别的时候外面已经让开了
        final inset = fullscreen ? MediaQuery.paddingOf(context) : EdgeInsets.zero;
        return Stack(
          fit: StackFit.passthrough,
          children: [
            viewer,
            Positioned.fill(child: BrushHud(transform: _tc, frame: _frame!, inset: inset)),
            if (widget.zoomEnabled && widget.outputSize != null)
              Positioned(
                left: inset.left,
                bottom: inset.bottom,
                child: ZoomReadout(
                  transform: _tc,
                  frame: _frame!,
                  onFit: _onReadoutTap,
                  accepts: _readoutAccepts,
                ),
              ),
          ],
        );
      },
    );
  }
}

class _ColorReadout extends StatelessWidget {
  final PickedColor picked;
  const _ColorReadout({required this.picked});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.8),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: AppColors.lightBorder),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 色块
          Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: Color.fromARGB(255, picked.r, picked.g, picked.b),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: AppColors.disabledText),
            ),
          ),
          const SizedBox(width: 8),
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'R${picked.r} G${picked.g} B${picked.b}',
                style: const TextStyle(
                  fontSize: 10.5,
                  fontFamily: 'monospace',
                  color: AppColors.textPrimary,
                ),
              ),
              Text(
                '${picked.hex}  L${picked.luma}',
                style: TextStyle(
                  fontSize: 10,
                  fontFamily: 'monospace',
                  color: AppColors.mediumText,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
