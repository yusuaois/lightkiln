import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/document/document.dart';
import '../../core/geometry/raster_frame.dart';
import '../../core/geometry/vec.dart';
import '../../core/geometry/view_transform.dart';
import '../../render/graph/shader_registry.dart';
import '../../render/graph/v2/doc_executor.dart';
import '../../render/graph/v2/doc_lod.dart';
import '../../render/graph/v2/doc_purposes.dart';
import '../../services/debug/error_log.dart';
import '../../state/providers.dart';
import '../../utils/clipboard.dart';
import '../../utils/single_pointer_gesture_detector.dart';

/// Color sampling layer: covers the preview and reads the color under the mouse from a small render
/// of the current picture.
///
/// Mounted only in sampling mode. Renders the preview at [_readbackEdge] px, reads it back once and
/// samples from that buffer on mouse moves. Renders again only when parameters change.
///
/// Releasing the pointer copies the color.
class ColorPickerOverlay extends ConsumerStatefulWidget {
  final ShaderRegistry shaders;
  final ui.Image sourceImage;
  final EditDocument params;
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

  /// All but the trackpad, on which two fingers pan the picture. A click on it comes as a mouse.
  static final _devices = {...PointerDeviceKind.values}..remove(PointerDeviceKind.trackpad);

  Uint8List? _rgba; // Pixels of the small render.
  int _rbW = 0, _rbH = 0;
  bool _rendering = false;
  bool _stale = false; // Photo or edits changed during the render: render again afterwards.
  Offset? _cursor; // Current cursor position.
  Offset? _released; // Where the pointer was released, until the color there is copied.
  /// Shares the render cache of the photo with the preview.
  late DocRenderExecutor _executor = DocRenderExecutor(widget.shaders, cache: ref.read(renderCacheProvider));

  @override
  void initState() {
    super.initState();
    _render();
  }

  @override
  void didUpdateWidget(ColorPickerOverlay old) {
    super.didUpdateWidget(old);
    if (old.shaders != widget.shaders) {
      _executor = DocRenderExecutor(widget.shaders, cache: ref.read(renderCacheProvider));
    }
    if (!identical(old.params, widget.params) ||
        old.sourceImage != widget.sourceImage ||
        old.shaders != widget.shaders) {
      _render();
    }
  }

  Future<void> _render() async {
    _stale = _rendering;
    if (_rendering) return;
    _rendering = true;
    try {
      final src = widget.sourceImage;
      final doc = widget.params;

      // The same render graph as the preview, so that the values match the picture. The purpose
      // only sets the level.
      final result = await _executor.render(
        DocRenderRequest(
          document: doc,
          purpose: DocPurpose.colorPicker,
          source: CanonicalSource(src, doc.source),
          outputLod: wholeImageLod(doc, DocPurpose.colorPicker, _readbackEdge),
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
    } catch (e, st) {
      debugPrint('[ColorPicker] failed: ${describeError(e, st)}');
    } finally {
      _rendering = false;
      if (_stale && mounted) _render();
      if (mounted) _copyReleased();
    }
  }

  void _updateReadingAt(Offset localPos) {
    final color = _colorAt(localPos);
    if (color != null) ref.read(pickedColorProvider.notifier).set(color);
  }

  /// Null until the first render has been read.
  PickedColor? _colorAt(Offset localPos) {
    final rgba = _rgba;
    if (rgba == null || _rbW == 0 || _rbH == 0) return null;

    // The readback covers the whole output: take the pixel that contains the point.
    final n = ViewTransform.normalized(
      displaySize: widget.displaySize,
    ).displayToOutput(localPos);
    final nx = n.x.clamp(0.0, 1.0), ny = n.y.clamp(0.0, 1.0);
    final u = RasterFrame.covering(1, 1, _rbW, _rbH).toPixel(Vec2(nx, ny));
    final px = u.x.floor().clamp(0, _rbW - 1);
    final py = u.y.floor().clamp(0, _rbH - 1);

    final idx = (py * _rbW + px) * 4;
    if (idx < 0 || idx + 3 >= rgba.length) return null;
    return PickedColor(rgba[idx], rgba[idx + 1], rgba[idx + 2], nx, ny);
  }

  void _leave() {
    _cursor = null;
    ref.read(pickedColorProvider.notifier).set(null);
  }

  void _onRelease() {
    _released = _cursor;
    _copyReleased();
  }

  /// Copies the color at [_released]. Does nothing during a render, whose end calls it again: until
  /// then the pixels are those of the picture before.
  Future<void> _copyReleased() async {
    final at = _released;
    if (at == null || _rendering) return;
    _released = null;
    final hex = _colorAt(at)?.hex;
    if (hex == null) return;
    final messenger = ScaffoldMessenger.of(context);
    final copied = await copyText(hex);
    messenger
      // With hideCurrentSnackBar the messages of quick clicks queue up and show an older color.
      ..removeCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(copied ? tr('colorCopied', args: [hex]) : tr('copyFailed')),
          duration: const Duration(seconds: 2),
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        MouseRegion(
          cursor: SystemMouseCursors.precise,
          // Mouse hover on desktop.
          onHover: (e) {
            _cursor = e.localPosition;
            _updateReadingAt(e.localPosition);
          },
          // The mouse left the area.
          onExit: (_) => _leave(),
          child: Listener(
            behavior: HitTestBehavior.translucent,
            // The system took the pointer, as for the back gesture. A drag then ends as if released.
            onPointerCancel: (_) => _leave(),
            child: SinglePointerGestureDetector(
              behavior: HitTestBehavior.translucent,
              supportedDevices: _devices,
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
              onTapUp: (_) => _onRelease(),
              // A mouse click that slips by a few pixels is a drag.
              onPanEnd: (_) => _onRelease(),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ],
    );
  }
}
