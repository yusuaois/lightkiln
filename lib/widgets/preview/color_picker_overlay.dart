import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/adjustment_params.dart';
import '../../core/geometry/raster_frame.dart';
import '../../core/geometry/vec.dart';
import '../../core/geometry/view_transform.dart';
import '../../render/graph/purpose_table.dart';
import '../../render/graph/render_executor.dart';
import '../../render/graph/shader_registry.dart';
import '../../state/providers.dart';
import '../../utils/single_pointer_gesture_detector.dart';

/// 取色 readback 层：覆盖在预览上，捕获鼠标位置，从渲染后的小图取色
///
/// 仅在取色模式开启时挂载，渲染当前预览到 [_readbackEdge]px，readback 一次缓存；
/// 鼠标移动从缓存取点（不重渲染）；参数变化时重渲染
class ColorPickerOverlay extends ConsumerStatefulWidget {
  final ShaderRegistry shaders;
  final ui.Image sourceImage;
  final AdjustmentParams params;
  final Size displaySize;

  const ColorPickerOverlay({
    super.key,
    required this.shaders,
    required this.sourceImage,
    required this.params,
    required this.displaySize,
  });

  @override
  ConsumerState<ColorPickerOverlay> createState() => _ColorPickerOverlayState();
}

class _ColorPickerOverlayState extends ConsumerState<ColorPickerOverlay> {
  static const _readbackEdge = 512;

  Uint8List? _rgba; // 渲染后小图的像素
  int _rbW = 0, _rbH = 0;
  bool _rendering = false;
  Offset? _cursor; // 当前光标位置
  late RenderExecutor _executor = RenderExecutor(widget.shaders);

  @override
  void initState() {
    super.initState();
    _render();
  }

  @override
  void didUpdateWidget(ColorPickerOverlay old) {
    super.didUpdateWidget(old);
    if (old.shaders != widget.shaders) {
      _executor.dispose();
      _executor = RenderExecutor(widget.shaders);
    }
    if (old.params != widget.params ||
        old.sourceImage != widget.sourceImage ||
        old.shaders != widget.shaders) {
      _render();
    }
  }

  @override
  void dispose() {
    _executor.dispose();
    super.dispose();
  }

  Future<void> _render() async {
    if (_rendering) return;
    _rendering = true;
    try {
      final src = widget.sourceImage;
      final longest = src.width > src.height ? src.width : src.height;
      final scale = _readbackEdge / longest;
      final dw = (src.width * scale).round().clamp(16, _readbackEdge);
      final dh = (src.height * scale).round().clamp(16, _readbackEdge);

      // 与预览同一张渲染图（用途只决定 LOD），读数才与画面一致
      final result = await _executor.render(
        RenderRequest(
          document: widget.params,
          purpose: Purpose.colorPicker,
          source: src,
          lod: RenderLod.size(dw, dh),
        ),
      );
      final rendered = result.image;
      try {
        final bd = await rendered.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        );
        if (!mounted) return;
        _rgba = bd?.buffer.asUint8List();
        _rbW = rendered.width;
        _rbH = rendered.height;

        setState(() {
          /* rebuild */
        });
        if (_cursor != null) _updateReadingAt(_cursor!);
      } finally {
        rendered.dispose();
      }
    } catch (_) {
    } finally {
      _rendering = false;
    }
  }

  void _updateReadingAt(Offset localPos) {
    final rgba = _rgba;
    if (rgba == null || _rbW == 0 || _rbH == 0) return;

    // 读回图覆盖整个输出，取包含该点的像素（以前是 round(n · (w − 1))，偏向中心）
    final n = ViewTransform.normalized(
      displaySize: widget.displaySize,
    ).displayToOutput(localPos);
    final nx = n.x.clamp(0.0, 1.0), ny = n.y.clamp(0.0, 1.0);
    final u = RasterFrame.covering(1, 1, _rbW, _rbH).toPixel(Vec2(nx, ny));
    final px = u.x.floor().clamp(0, _rbW - 1);
    final py = u.y.floor().clamp(0, _rbH - 1);

    final idx = (py * _rbW + px) * 4;
    if (idx < 0 || idx + 3 >= rgba.length) return;
    ref
        .read(pickedColorProvider.notifier)
        .set(PickedColor(rgba[idx], rgba[idx + 1], rgba[idx + 2], nx, ny));
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        MouseRegion(
          cursor: SystemMouseCursors.precise,
          // 处理电脑端鼠标悬停
          onHover: (e) {
            _cursor = e.localPosition;
            _updateReadingAt(e.localPosition);
          },
          // 处理鼠标移出区域
          onExit: (_) {
            _cursor = null;
            ref.read(pickedColorProvider.notifier).set(null);
          },
          child: SinglePointerGestureDetector(
            behavior: HitTestBehavior.translucent,
            onTapDown: (d) {
              _cursor = d.localPosition;
              _updateReadingAt(d.localPosition);
            },
            onPanStart: (d) {
              _cursor = d.localPosition;
              _updateReadingAt(d.localPosition);
            },
            onPanUpdate: (d) {
              _cursor = d.localPosition;
              _updateReadingAt(d.localPosition);
            },
            child: const SizedBox.expand(),
          ),
        ),
      ],
    );
  }
}
