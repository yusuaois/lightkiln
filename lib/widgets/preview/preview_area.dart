import 'dart:io';
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import '../../core/theme/app_colors.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/raw_formats.dart';
import '../../core/geometry/geometry_chain.dart';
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
import 'multi_pass_preview.dart';
import 'hi_res_tile_grid_layer.dart';
import 'viewport_base_layer.dart';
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
        return _wrapPreviewContent(
          ref,
          SizedBox.fromSize(size: box, child: const ViewportBaseLayer()),
          box,
          state,
          params,
          enableHiResTiles: true,
          viewportSize: constraints.biggest,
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
    bool enableHiResTiles = false,
    Size? viewportSize,
  }) {
    // 高清瓦片层：底图之上、画笔 overlay 之下
    if (enableHiResTiles && viewportSize != null) {
      content = SizedBox.fromSize(
        size: displaySize,
        child: Stack(
          children: [
            content,
            HiResTileGridLayer(displaySize: displaySize),
          ],
        ),
      );
    }

    final selectedLocalId = ref.watch(selectedLocalIdProvider);
    final cropEditMode = ref.watch(cropEditModeProvider);

    final retouchTool = ref.watch(activeRetouchToolProvider);
    final presetBrush = ref.watch(activePresetBrushProvider);
    final onLocalPage = ref.watch(developToolProvider) == DevelopTool.local;

    // 修饰工具（工具栏选中时）优先；减淡 / 加深 / 海绵页是预设画笔；局部调整页上选中一个局部调整时
    // 显示它的 overlay（手柄、画笔、主体 / 智能选区、蒙版）。别的页面不显示，切走时蒙版提示随之消失
    Widget result = content;
    if (retouchTool != null && !cropEditMode) {
      result = Stack(
        fit: StackFit.expand,
        children: [
          content,
          Positioned.fill(
            child: RetouchOverlay(imageDisplaySize: displaySize, tool: retouchTool),
          ),
        ],
      );
    } else if (presetBrush != null && !cropEditMode) {
      // 减淡 / 加深 / 海绵：局部调整的预设画笔，一笔交给 commitPresetStroke
      result = Stack(
        fit: StackFit.expand,
        children: [
          content,
          Positioned.fill(
            child: LocalMaskOverlay(
              imageDisplaySize: displaySize,
              commitPresetStroke: (s) => commitPresetStroke(ref, presetBrush, s),
              // 只显示这支预设画笔自己的项的蒙版（切到另一支时不带着上一支的）
              isPresetItem: (l) => isPresetLocal(l, presetBrush),
            ),
          ),
        ],
      );
    } else if (onLocalPage && selectedLocalId != null && !cropEditMode) {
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
    final zoomableView = _ZoomableView(
      onTapNoZoom: () => ref.read(fullscreenPreviewProvider.notifier).set(true),
      ref: ref,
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

class _ZoomableView extends StatefulWidget {
  final Widget child;
  final VoidCallback onTapNoZoom; // 未缩放时单击 → 全屏
  final WidgetRef ref;
  const _ZoomableView({
    required this.child,
    required this.onTapNoZoom,
    required this.ref,
  });

  @override
  State<_ZoomableView> createState() => _ZoomableViewState();
}

class _ZoomableViewState extends State<_ZoomableView> {
  final _tc = TransformationController();
  static const _min = 1.0;
  static const _max = 8.0;

  double get _scale => _tc.value.getMaxScaleOnAxis();

  /// 单指在画面上画东西的工具（局部调整、修饰工具）激活时，单指不平移（双指缩放照常）
  bool get _panEnabled =>
      widget.ref.read(selectedLocalIdProvider) == null &&
      widget.ref.read(activeRetouchToolProvider) == null &&
      widget.ref.read(activePresetBrushProvider) == null;

  @override
  void initState() {
    super.initState();
    _tc.addListener(_onZoomChanged);
  }

  void _onZoomChanged() {
    widget.ref.read(zoomScaleProvider.notifier).set(_scale);
    widget.ref.read(viewportTransformProvider.notifier).set(_tc.value.clone());
  }

  void _reset() {
    _tc.value = Matrix4.identity();
    setState(() {
      /* rebuild */
    });
  }

  @override
  void dispose() {
    _tc.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onDoubleTap: _scale > 1.01 ? _reset : null, // 放大状态双击复位
      onTap: _scale <= 1.01 ? widget.onTapNoZoom : null, // 未放大进全屏
      child: InteractiveViewer(
        transformationController: _tc,
        minScale: _min,
        maxScale: _max,
        panEnabled: _panEnabled,
        scaleEnabled: true,
        clipBehavior: Clip.hardEdge,
        onInteractionEnd: (_) => setState(() {
          /* rebuild */
        }),
        child: widget.child,
      ),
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
