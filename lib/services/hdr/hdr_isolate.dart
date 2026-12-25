import 'dart:isolate';

import 'package:flutter/foundation.dart';

import '../../core/constants/hdr_constants.dart';
import '../debug/debug_log_service.dart';
import 'hdr_fusion_service.dart';
import 'image_alignment_service.dart';

/// HDR 融合 Isolate 参数
class HdrIsolateParams {
  final SendPort sendPort;
  final List<Uint8List> images;
  final int width;
  final int height;
  final int levels;
  final bool align;
  final SendPort? progressPort;
  final String? logFilePath;
  HdrIsolateParams({
    required this.sendPort,
    required this.images,
    required this.width,
    required this.height,
    this.levels = 5,
    this.align = true,
    this.progressPort,
    this.logFilePath,
  });
}

/// 融合好的图：8 位 RGBA。对齐会把不是每张都有的边裁掉，所以可能比源图小
class HdrFusionResult {
  final Uint8List rgba;
  final int width;
  final int height;
  const HdrFusionResult({required this.rgba, required this.width, required this.height});
}

/// 有 [count] 张没能对齐，停下来等：往 [goOn] 发什么都行，就照它们原样接着融合；不要了就把这个 isolate kill 掉
class HdrUnaligned {
  final int count;
  final SendPort goOn;
  const HdrUnaligned(this.count, this.goOn);
}

/// Isolate 入口：执行图像对齐 + Mertens 曝光融合
/// 成功发送 [HdrFusionResult]，失败发送 String（错误信息）；有没能对齐的，融合之前先发 [HdrUnaligned]、等到回答
/// 通过 progressPort 发送 0.0~1.0 进度（0~0.3 对齐，0.3~0.9 融合）
Future<void> hdrFuseIsolate(HdrIsolateParams p) async {
  DebugLogService.setupIsolateLogging(logFilePath: p.logFilePath);
  try {
    debugPrint(
      '[HDR:isolate] Starting: '
      '${p.images.length} images, ${p.width}x${p.height}, '
      'align=${p.align}',
    );

    // 进度分配（对话框绝对进度）：
    // decode 0~kProgressDecodeEnd → 对齐 ~kProgressAlignEnd → 融合 ~kProgressFusionEnd → save kProgressSaveStart~1.0
    // align=false 时：decode 0~kProgressDecodeEnd → 融合 kProgressDecodeEnd~kProgressFusionEnd（无缝衔接）

    // 阶段 1：图像对齐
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
          // 对齐占对话框 kProgressDecodeEnd~kProgressAlignEnd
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
      // 通知 screen：无对齐阶段，直接进入融合
      p.progressPort?.send(-1.0);
    }

    // 阶段 2：曝光融合
    final fusionStart = didAlign ? kProgressAlignEnd : kProgressDecodeEnd;
    debugPrint('[HDR:isolate] Starting fusion: ${w}x$h');
    final result = HdrFusionService.fuse(
      images,
      w,
      h,
      levels: p.levels,
      onProgress: (progress) {
        // 融合从 fusionStart 到 kProgressFusionEnd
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
