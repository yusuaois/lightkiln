import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/raw_formats.dart';
import '../../core/geometry/geometry_chain.dart';
import '../../core/geometry/preview_zoom.dart';
import '../../core/geometry/vec.dart';
import '../../core/geometry/view_transform.dart';
import '../../core/document/document.dart';
import '../../core/models/geometry_adapter.dart';
import '../../services/app/user_error.dart';
import '../../state/providers.dart';
import 'center_above_bottom.dart';
import 'color_picker_overlay.dart';
import 'crop_overlay.dart';
import 'crop_panel.dart';
import '../../render/graph/v2/doc_purposes.dart';
import '../app/import_photos.dart';
import '../app/update_notice.dart';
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
        color: AppColors.warning,
        title: tr("decodeFailed"),
        // Known errors (unsupported compression) show the file name and the reason, others are
        // shown as they are.
        body: userErrorText(e, path: ref.watch(activeFilePathProvider)),
      ),
      data: (state) {
        if (state == null) return _buildEmpty(context);
        return _PreviewContent(key: ObjectKey(state.uiImage), state: state);
      },
    );
  }

  Widget _buildEmpty(BuildContext context) {
    final content = Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(
            Icons.photo_library_outlined,
            size: 64,
            color: AppColors.textOff,
          ),
          const SizedBox(height: 20),
          FilledButton.icon(
            onPressed: () => importPhotos(context),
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
    return LayoutBuilder(
      builder: (context, box) => SingleChildScrollView(
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: box.maxHeight),
          child: CenterAboveBottom(
            center: content,
            bottom: SizedBox(
              width: 360 + 2 * AppSpacing.lg,
              child: UpdateNotice(
                key: startPageUpdateNotice,
                margin: const EdgeInsets.fromLTRB(AppSpacing.lg, AppSpacing.sm, AppSpacing.lg, AppSpacing.lg),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ---- Picture ----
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
    // Show the watermark only on its own page: while it covers the picture, painting, sampling and
    // zooming are not possible.
    if (ref.watch(developToolProvider) == DevelopTool.watermark &&
        ref.watch(watermarkConfigProvider.select((c) => c.enabled))) {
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
    // Split comparison: neither side has orientation, straighten, flip or crop (lens and
    // perspective stay), so both have the same framing.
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

                // Cropping shows the whole oriented image without the crop. The orientation part of
                // the geometry chain gives the matrix.
                final chain = GeometryChain.of(params.source, draft.geometry);
                final margin = CropOverlay.marginIn(constraints.biggest);
                final displaySize = applyBoxFit(
                  BoxFit.contain,
                  chain.sizeOf(GeoSpace.oriented),
                  constraints.deflate(EdgeInsets.all(margin)).biggest,
                ).destination;
                final view = ViewTransform(
                  outputSize: chain.sizeOf(GeoSpace.oriented),
                  displaySize: displaySize,
                );
                // The child is the unrotated image at display scale: child coordinates ÷ scale →
                // pixels of the chain → oriented → display.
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
                          // Cropping renders the document without the crop group but with lens and
                          // perspective. The matrix above applies orientation, straighten and flip,
                          // and CropOverlay draws the frame.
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
                  // Cropping shows another picture (the whole image), so it does not share zoom and
                  // pan with the main preview.
                  viewKey: ('crop', state.path),
                  // The crop frame is drawn outside and does not zoom: the picture stays at fit.
                  zoomEnabled: false,
                );
                return Stack(
                  alignment: Alignment.center,
                  children: [
                    imageContent,
                    SizedBox.expand(child: CropOverlay(imageDisplaySize: displaySize)),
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
        // ViewportRenderNotifier renders the main preview: displaySize selects the level, the
        // viewport the tiles. Use a microtask, because providers must not change during build.
        final viewport = constraints.biggest;
        final edges = (idle: idle, dragging: dragging, matchScreen: previewQ != PreviewQuality.low);
        Future.microtask(() {
          ref.read(previewEdgesProvider.notifier).set(edges);
          ref.read(hiResDisplaySizeProvider.notifier).set(box);
          // Render only the tiles visible in the viewport.
          ref.read(hiResViewportSizeProvider.notifier).set(viewport);
        });
        final out = params.chain.sizeOf(GeoSpace.output);
        return _wrapPreviewContent(
          ref,
          SizedBox.fromSize(size: box, child: const ViewportBaseLayer()),
          box,
          state,
          params,
          // Same photo and output size mean the same picture, which keeps zoom and pan (see
          // PreviewZoomView).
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
    // Tiles, above the base and below the brush overlay.
    if (enableHiResTiles && viewportSize != null) {
      content = SizedBox.fromSize(
        size: displaySize,
        child: Stack(
          children: [
            content,
            HiResTileGridLayer(displaySize: displaySize),
            // Mask hint, rendered by the viewport.
            MaskHintLayer(displaySize: displaySize),
            // Traces for frames of a stroke without a rendered result.
            const LiveTraceLayer(),
          ],
        ),
      );
    }

    final retouchTool = ref.watch(activeRetouchToolProvider);
    final presetBrush = ref.watch(activePresetBrushProvider);
    final overlay = ref.watch(_toolOverlayProvider);

    // Overlay of the local adjustments: handles, brush, subject and smart select. The mask hint
    // goes away with it.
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
      // Dodge, burn and sponge: preset brushes of local adjustments. presetStrokePlacement decides
      // where a stroke goes.
      result = Stack(
        fit: StackFit.expand,
        children: [
          content,
          Positioned.fill(
            child: LocalMaskOverlay(
              imageDisplaySize: displaySize,
              presetPlacement: (read) => presetStrokePlacement(read, presetBrush),
              // Show only masks of items made by this brush, not those of the previous one.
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

    // Color sampling mode.
    final picker = _wrapColorPicker(
      ref,
      result,
      displaySize,
      state,
      params,
    );
    // Extends over the black area around the photo.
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
    // Read-only on a geometry mismatch, with a banner that offers "Remap proportionally".
    final withBanner = Stack(
      children: [
        inner,
        // Switching photos clears the picture, and a RAW takes a while to decode.
        if (ref.watch(imageNotifierProvider.select((image) => image.isLoading)))
          const Positioned.fill(child: _DelayedProgress()),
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

  /// Small window with a preview of super-resolution.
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

/// A progress ring that fades in after a moment, so that it does not flash when loading is quick.
class _DelayedProgress extends StatelessWidget {
  const _DelayedProgress();

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 400),
      curve: const Interval(0.6, 1),
      builder: (_, opacity, child) => Opacity(opacity: opacity, child: child),
      child: const Center(child: CircularProgressIndicator(strokeWidth: 2)),
    ),
  );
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

  static final _style = AppTypography.caption.copyWith(color: AppColors.text3);

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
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

  double _measure(String s, TextScaler scaler) {
    final tp = TextPainter(
      text: TextSpan(text: s, style: _style),
      maxLines: 1,
      textDirection: ui.TextDirection.ltr,
      textScaler: scaler,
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
    final scaler = MediaQuery.textScalerOf(context);
    return SizedBox(
      height: 7 + scaler.scale(11),
      child: LayoutBuilder(
        builder: (ctx, constraints) {
          final avail = constraints.maxWidth;
          final textW = _measure(widget.text, scaler);
          final overflow = textW > avail;

          // Do not scroll when it fits, or the start page would repaint all the time.
          if (overflow != _ticker.isActive) {
            _last = null;
            if (overflow) {
              _ticker.start();
            } else {
              _ticker.stop();
            }
          }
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

class _CenterMessage extends StatelessWidget {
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
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildIconHeader(),
            const SizedBox(height: 8),
            _buildBodyText(),
            const SizedBox(height: 8),
            _buildOpenButton(context),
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
          textAlign: TextAlign.center,
          style: AppTypography.headline.copyWith(color: color),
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
        style: AppTypography.label.copyWith(color: AppColors.text2),
      ),
    );
  }

  static Widget _buildOpenButton(BuildContext context) {
    return FilledButton.icon(
      onPressed: () => importPhotos(context),
      icon: Icon(
        Platform.isAndroid ? Icons.folder_copy_outlined : Icons.folder_open,
      ),
      label: Text(Platform.isAndroid ? tr("folderImport") : tr("imageChoose")),
    );
  }
}

/// Overlays that draw on the main preview.
enum _ToolOverlay { retouch, presetBrush, local }

/// The overlay now on the picture: retouch tools first, then the pages of preset brushes, then the
/// local adjustments page while one is selected.
///
/// Null on other pages and while cropping: a local adjustment stays selected when the page changes,
/// but there is no brush then. Both the overlay and whether a brush is active depend only on this.
final _toolOverlayProvider = Provider<_ToolOverlay?>((ref) {
  if (ref.watch(cropEditModeProvider)) return null;
  if (ref.watch(activeRetouchToolProvider) != null) return _ToolOverlay.retouch;
  if (ref.watch(activePresetBrushProvider) != null) return _ToolOverlay.presetBrush;
  final onLocalPage = ref.watch(developToolProvider) == DevelopTool.local;
  return onLocalPage && ref.watch(selectedLocalIdProvider) != null ? _ToolOverlay.local : null;
});

/// Zoom and pan of the preview (InteractiveViewer).
///
/// The transform lives in the controller of this widget, which publishes it as `zoomScaleProvider`
/// and `viewportTransformProvider`. Tiles use those to select level and visible area, and the brush
/// divides its cursor and radius by them, so **the transform on screen and the one in the providers
/// must be the same**.
///
/// This widget gets rebuilt: its parent uses `ObjectKey(uiImage)` as key, and color sampling and
/// fullscreen move it in the tree. A new controller then follows these rules:
/// - **Same picture** ([viewKey]: photo and output size): keep zoom and pan from the providers.
///   Examples are the change from PPG to AHD, color sampling, fullscreen, and comparison or
///   watermark preview.
/// - **Another picture** (another photo, a committed crop with another output size, entering or
///   leaving cropping): reset to fit and publish that.
/// - **Another preview area** (size or device pixel ratio): the picture keeps its size on screen
///   and the point in the center ([PreviewFrame.refit]).
///
/// At integer multiples of 1:1 the translation is rounded so that the origin of the picture lies on
/// a physical pixel ([PreviewFrame.align]), once a drag or a change of the area has settled.
class PreviewZoomView extends ConsumerStatefulWidget {
  final Widget child;
  final VoidCallback onTapNoZoom; // Single tap at fit, enters fullscreen.

  /// Identifies the picture (photo and output size), compared with `==`.
  final Object viewKey;

  /// Display size of the picture fitted into the viewport with BoxFit.contain. [child] centers it.
  final Size displaySize;

  /// Output size in pixels, for 1:1 and the zoom limit. Without it there is no percentage.
  final Size? outputSize;

  /// Whether zoom and pan are available. Not while cropping.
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

  /// Preview area at the last layout.
  PreviewFrame? _frame;

  /// The controller has its initial value for [PreviewZoomView.viewKey], kept or reset. Decided
  /// again when [viewKey] changes.
  bool _adopted = false;

  /// See [PreviewViewAnchor.base].
  Matrix4 _base = Matrix4.identity();
  PreviewFrame? _baseFrame;

  /// The controller is being changed during build, where providers must not change: [_adopt]
  /// publishes later.
  bool _quiet = false;

  double get _scale => _tc.value.getMaxScaleOnAxis();

  // ---- Lock and settle ----
  //
  // After a drag InteractiveViewer keeps gliding: every frame it sets the translation to an
  // absolute value from before, and it cannot be stopped from outside. When something else sets the
  // transform meanwhile (another preview area, rounding), lock it there and undo what the glide
  // writes, until the picture settles or another gesture or wheel event starts.

  Matrix4? _lock;

  /// InteractiveViewer may still change the transform: from the start of a finger or mouse gesture
  /// until its glide ends.
  bool _viewerMoving = false;

  /// Frames without movement until the picture counts as settled. In the first frame after release
  /// the glide has not moved yet.
  static const _stillFrames = 3;
  late final Ticker _settle;
  int _still = 0;
  bool _moved = false;

  /// Round once after settling, at integer multiples.
  bool _alignWhenStill = false;

  /// Whether the rounded transform counts as set by the user ([_base]): yes after a gesture, no
  /// after a change of the preview area.
  bool _alignIsUser = false;

  /// Pointers down in the preview area.
  final _down = <int>{};

  void _watchSettle({bool align = false, bool user = false}) {
    if (align) {
      _alignWhenStill = true;
      _alignIsUser = user;
    }
    _still = 0;
    _moved = false;
    // Not while a pointer is down. Starts on release.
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
    // The glide may not be over (it waits at a boundary): [_place] locks, then wait for it to end.
    _place(m, user: _alignIsUser);
    if (_viewerMoving) _watchSettle();
  }

  /// [m] rounded at integer multiples of 1:1, unchanged at others.
  Matrix4 _aligned(Matrix4 m) {
    final frame = _frame, box = context.findRenderObject();
    if (frame == null || box is! RenderBox || !box.hasSize || !frame.isWholeRatio(m.getMaxScaleOnAxis())) return m;
    return frame.align(m, box.localToGlobal(Offset.zero));
  }

  /// Sets the transform to [m]. [user]: counts as set by the user ([_base]).
  void _place(Matrix4 m, {required bool user}) {
    _lock = _viewerMoving ? m : null;
    final base = _base, baseFrame = _baseFrame;
    _tc.value = m.clone();
    _base = user ? m : base;
    _baseFrame = user ? _frame : baseFrame;
    _publish();
  }

  // ---- Shortcuts ----

  late final PreviewZoomTarget _target;

  /// Position of mouse or stylus in the preview area, null when outside.
  Offset? _pointer;

  void _onPointerAt(PointerEvent e) {
    if (e.kind != PointerDeviceKind.touch) _pointer = e.localPosition;
  }

  bool _onCommand(PreviewZoomCommand command) {
    final frame = _frame;
    if (frame == null) return false;
    // During a stroke or a drag of a handle or slider the picture does not move.
    if (ref.read(renderSchedulerProvider).interacting) return true;
    final zoom = _scale, one = frame.oneToOne;
    final to = switch (command) {
      PreviewZoomCommand.fit => 1.0,
      // For small images 1:1 is below fit: do nothing.
      PreviewZoomCommand.oneToOne => one == null || one <= 1 ? zoom : one,
      PreviewZoomCommand.zoomIn => frame.stepUp(zoom),
      PreviewZoomCommand.zoomOut => frame.stepDown(zoom),
      PreviewZoomCommand.toggle => frame.toggled(zoom),
    };
    if (to == zoom) {
      // Fit chosen after the preview area changed: do not zoom in again when it changes back.
      if (command == PreviewZoomCommand.fit) _setView(Matrix4.identity());
      return true;
    }
    final center = frame.viewport.center(Offset.zero);
    final at = command == PreviewZoomCommand.toggle ? _pointer ?? center : center;
    // Over the black area, use the nearest point on the photo as the center, so that its edge does
    // not move.
    _setView(_aligned(frame.zoomTo(_tc.value, to, frame.nearestOnPicture(_tc.value, at))));
    return true;
  }

  /// The user sets the picture to [m], by key, by the zoom readout or by double-click.
  void _setView(Matrix4 m) {
    if (_palmLock != null) _palmLock = m;
    if (_beforeTouches != null) _beforeTouches = m.clone();
    _place(m, user: true);
    if (_viewerMoving) _watchSettle();
    // "Double-click to reset" and "tap for fullscreen" depend on whether it is zoomed in.
    setState(() {});
  }

  // ---- Pan with a key held (space) or with the middle or right mouse button ----
  //
  // InteractiveViewer pans, since its recognizer accepts any mouse button. This only sets
  // panEnabled and keeps the pointer away from what is on the picture.

  /// Pointers that went down this way. They pan until released, even when the key is released
  /// earlier.
  final _panPointers = <int>{};

  bool _startsPan(PointerDownEvent e) => widget.zoomEnabled && (ref.read(previewPanHoldProvider) || _isPanButton(e));

  /// Mouse only: the side buttons of a stylus have the same bits as the right and middle buttons.
  /// Alt + right-button drag changes the brush ([BrushResizeRegion]).
  bool _isPanButton(PointerDownEvent e) =>
      e.kind == PointerDeviceKind.mouse &&
      (e.buttons == kMiddleMouseButton || e.buttons == kSecondaryMouseButton && !ref.read(altHeldProvider));

  void _onPointerDown(PointerDownEvent e) {
    _onPointerAt(e);
    if (_startsPan(e)) setState(() => _panPointers.add(e.pointer));
    _down.add(e.pointer);
    _settle.stop();
  }

  /// Two fingers move on a trackpad: pan also with a brush active. Only sets panEnabled; the cursor
  /// stays, and the picture still gets pointers. Not when a stroke was running at the start.
  bool _trackpadPan = false;

  void _onPanZoomStart(PointerPanZoomStartEvent e) {
    if (!widget.zoomEnabled || ref.read(renderSchedulerProvider).interacting) return;
    setState(() => _trackpadPan = true);
  }

  void _onPanZoomEnd(PointerPanZoomEndEvent e) {
    if (_trackpadPan) setState(() => _trackpadPan = false);
  }

  void _onPointerGone(PointerEvent e) {
    // The release also arrives here when this preview was replaced during the press.
    if (!mounted) return;
    if (e is PointerUpEvent) _onPointerAt(e);
    if (_panPointers.contains(e.pointer)) setState(() => _panPointers.remove(e.pointer));
    if (!_down.remove(e.pointer) || _down.isNotEmpty) return;
    if (_alignWhenStill || _viewerMoving) _watchSettle();
  }

  void _onInteractionStart(ScaleStartDetails d) {
    _lock = null;
    _alignWhenStill = false;
    // A wheel event does not stop the glide and has no pointer.
    if (d.pointerCount == 0) return;
    _settle.stop();
    _viewerMoving = true;
  }

  void _onInteractionEnd(ScaleEndDetails d) {
    // "Double-click to reset" and "tap for fullscreen" depend on whether it is zoomed in.
    setState(() {});
    if (_viewerMoving) _watchSettle(align: true, user: true);
  }

  // ---- Palm down first (stylus mode with a brush tool) ----
  //
  // A palm that touches before the stylus counts as touch and would pan or zoom, because the system
  // rejects touch only when the stylus is near. The first stylus event (hover or down) stops pan
  // and zoom and undoes what these touches changed. They work again once all of them are released
  // and no stylus event has come for [kPalmQuiet].
  //
  // Uses the global pointer route, registered only for this. Overlay and tiles are below this
  // widget, so a touch counts when it lands on this widget.

  /// Time without stylus events before touch works again.
  static const kPalmQuiet = Duration(milliseconds: 300);

  bool _palmRoute = false;

  /// Touch pointers that are down on the picture.
  final _touches = <int>{};

  /// Transform when the first touch pointer went down.
  Matrix4? _beforeTouches;

  /// Pan and zoom are stopped: the transform is locked to [_palmLock], also against moves already
  /// delivered.
  bool _palm = false;
  Matrix4? _palmLock;

  /// No stylus event during [kPalmQuiet].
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

  /// Adds or removes the global route for the palm. Called in build, for stylus mode with a brush
  /// tool.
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

  /// Resets the palm state. Without setState, since it is called in build, when the picture changes
  /// and when the app loses focus: the caller decides about a rebuild.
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
    // Palm down first: stop pan and zoom and undo what it changed.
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

  /// The app loses focus or goes to the background: touch pointers may never be released, so clear
  /// the palm state.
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

  /// Sets the controller at layout, when the size of the preview area is known: keeps the transform
  /// of the provider when it belongs to this picture, converts it when the area changed, and resets
  /// it for another picture.
  void _adopt(Size viewport) {
    final frame = PreviewFrame(
      viewport: viewport,
      display: widget.displaySize,
      output: widget.outputSize,
      // The same value that ViewportRenderNotifier uses to select the level.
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
        // Do not lock while a finger is down: its next move continues from the same point of the
        // picture.
        if (_viewerMoving && _down.isEmpty) _lock = m;
        if (_palmLock != null) _palmLock = m;
        if (_beforeTouches != null) _beforeTouches = m.clone();
        // Rounding needs the position of the area on screen, unknown during layout. Wait until
        // repeated changes settle.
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
    // After the palm has stopped pan and zoom, moves already delivered to InteractiveViewer still
    // change the transform before the rebuild: undo them. The same for the glide ([_lock]).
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

  /// Publishes the transform of the controller together with the picture it belongs to. Does not
  /// touch the providers when nothing changed, so that listeners do not see a changed viewport
  /// after a rebuild.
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

  /// Tap on the zoom readout in the lower left corner.
  bool _onReadoutTap() {
    if (ref.read(renderSchedulerProvider).interacting) return false;
    _reset();
    return true;
  }

  /// While the stylus is in use, a finger on the readout is most likely the palm.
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
    // With an overlay that paints, one finger and the left mouse button do not pan, while pinch
    // still zooms. In stylus mode fingers do not paint, so one finger pans.
    final brushTool = ref.watch(_toolOverlayProvider) != null;
    _syncPalmRoute(stylusMode && brushTool);
    // Compute again on a display with another device pixel ratio ([_adopt]).
    MediaQuery.maybeDevicePixelRatioOf(context);
    final panHold = ref.watch(previewPanHoldProvider);
    final panning = panHold || _panPointers.isNotEmpty;
    return MouseRegion(
      // Keeps the position known when the preview is replaced under a resting pointer, as in
      // fullscreen.
      onEnter: _onPointerAt,
      onExit: (_) => _pointer = null,
      // Windows has no grab cursor and would show the arrow.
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
            onDoubleTap: _scale > kFitZoomTolerance && !panHold ? _reset : null, // Double-click resets when zoomed in.
            // Enters fullscreen at fit. Not with a brush tool in stylus mode, where a tap cannot be
            // told from a light touch of the palm.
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
              // Always wrap it: adding it on press would rebuild the subtree and lose a running
              // stroke.
              child: IgnorePointer(ignoring: panning, child: widget.child),
            ),
          ),
        );
        // Avoid the system insets in fullscreen. Otherwise the parent does it.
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
          // Color swatch.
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
