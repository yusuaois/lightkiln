import 'dart:isolate';

import 'package:flutter/foundation.dart';

import '../../core/constants/hdr_constants.dart';
import '../debug/debug_log_service.dart';
import 'hdr_fusion_service.dart';
import 'image_alignment_service.dart';

/// Arguments of the fusion isolate.
class HdrIsolateParams {
  final SendPort sendPort;
  final List<Uint8List> images;
  final int width;
  final int height;
  final bool align;
  final SendPort? progressPort;
  final String? logFilePath;
  HdrIsolateParams({
    required this.sendPort,
    required this.images,
    required this.width,
    required this.height,
    this.align = true,
    this.progressPort,
    this.logFilePath,
  });
}

/// The fused photo, 8-bit RGBA. May be smaller than the sources, because the alignment crops edges
/// that not all photos cover.
class HdrFusionResult {
  final Uint8List rgba;
  final int width;
  final int height;
  const HdrFusionResult({required this.rgba, required this.width, required this.height});
}

/// [count] photos could not be aligned, and the isolate waits.
///
/// Send anything to [goOn] to fuse them as they are, or kill the isolate.
class HdrUnaligned {
  final int count;
  final SendPort goOn;
  const HdrUnaligned(this.count, this.goOn);
}

/// Entry point of the isolate: alignment, then Mertens fusion.
///
/// Sends [HdrFusionResult], or a String on failure. When photos cannot be aligned it first sends
/// [HdrUnaligned] and waits. Progress goes to progressPort.
Future<void> hdrFuseIsolate(HdrIsolateParams p) async {
  DebugLogService.setupIsolateLogging(logFilePath: p.logFilePath);
  try {
    debugPrint(
      '[HDR:isolate] Starting: '
      '${p.images.length} images, ${p.width}x${p.height}, '
      'align=${p.align}',
    );

    // Progress as shown in the dialog: decode up to kProgressDecodeEnd, alignment up to
    // kProgressAlignEnd, fusion up to kProgressFusionEnd, saving from kProgressSaveStart. Without
    // alignment the fusion starts at kProgressDecodeEnd.

    List<Uint8List> images = p.images;
    int w = p.width;
    int h = p.height;
    final bool didAlign = p.align && images.length > 1;

    if (didAlign) {
      debugPrint('[HDR:isolate] Aligning images...');
      final alignResult = ImageAlignmentService.align(
        images: images,
        width: w,
        height: h,
        onProgress: (progress) {
          p.progressPort?.send(
            kProgressDecodeEnd +
                progress * (kProgressAlignEnd - kProgressDecodeEnd),
          );
        },
      );
      images = alignResult.images;
      w = alignResult.width;
      h = alignResult.height;
      final unaligned = alignResult.unaligned;
      debugPrint('[HDR:isolate] Alignment done: ${w}x$h, $unaligned not aligned');
      if (unaligned > 0) {
        final answer = ReceivePort();
        p.sendPort.send(HdrUnaligned(unaligned, answer.sendPort));
        await answer.first;
      }
    } else {
      // Tells the dialog that there is no alignment phase.
      p.progressPort?.send(-1.0);
    }

    final fusionStart = didAlign ? kProgressAlignEnd : kProgressDecodeEnd;
    debugPrint('[HDR:isolate] Starting fusion: ${w}x$h');
    final result = HdrFusionService.fuse(
      images,
      w,
      h,
      onProgress: (progress) {
        p.progressPort?.send(
          fusionStart + progress * (kProgressFusionEnd - fusionStart),
        );
      },
    );
    debugPrint('[HDR:isolate] Fusion complete: ${result.length} bytes');
    p.sendPort.send(HdrFusionResult(rgba: result, width: w, height: h));
  } catch (e, st) {
    debugPrint('[HDR:isolate] Failed: $e');
    debugPrint('[HDR:isolate] Stack: $st');
    p.sendPort.send('HDR fusion failed: $e');
  }
}
