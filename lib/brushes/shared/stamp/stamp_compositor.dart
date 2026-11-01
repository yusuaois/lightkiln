import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/geometry/geometry_chain.dart';
import '../../../core/geometry/view_transform.dart';
import '../../../render/graph/shader_registry.dart';
import '../../../state/providers.dart';
import '../../../utils/brush_preview_utils.dart';
import '../../../utils/shader_pass_util.dart';
import 'spot_data_texture.dart';
import 'stamp_mark.dart';

/// GPU 增量合成预览管理器
///
/// 独立于 [State] 生命周期，通过构造函数注入依赖，
/// 所有需要 [WidgetRef] 的方法接受 [ref] 参数
class StampCompositor<T extends StampMark> {
  StampCompositor({
    required this.getImageDisplaySize,
    required this.getGeometry,
    required this.getSourceImage,
    required this.logTag,
    required this.shaderKey,
    required this.isMounted,
    required this.onNeedsRebuild,
    this.getHistorySourceImage,
  });

  /// 取当前值而不是构造时的值：overlay 存活期间显示尺寸、裁剪、透视都可能变
  final Size Function() getImageDisplaySize;
  final GeometryChain Function() getGeometry;
  final ui.Image? Function() getSourceImage;
  final String logTag;
  final String shaderKey;
  final bool Function() isMounted;
  final VoidCallback onNeedsRebuild;

  /// History Brush 专用：历史快照采样源（默认 null，不影响现有画笔）
  /// 非 final，子类可在 onInitState 中设置
  ui.Image? Function()? getHistorySourceImage;

  ui.Image? compositedImage;
  int compositedCount = 0;
  bool compositing = false;
  static const _kCompositeBatchSize = 8;

  /// 屏幕坐标 → marks 所在空间（镜头校正后、透视之前）的归一化坐标
  ///
  /// 经过裁剪、方向和透视的逆；落在显示区外时先钳到画面边缘。画面内的点透视逆总有定义
  Offset screenToSource(Offset screen) => ChainView(
    getGeometry(),
    getImageDisplaySize(),
    GeoSpace.lensCorrected,
  ).displayToSpaceNorm(screen)!;

  /// 释放 compositedImage
  void disposeComposited() {
    compositedImage?.dispose();
    compositedImage = null;
  }

  /// 重置合成状态（新笔画开始时调用）
  void reset() {
    disposeComposited();
    compositedCount = 0;
  }

  /// 异步触发增量合成，带并发守卫
  ///
  /// [force] 为 true 时忽略 batch 阈值，强制全量合成
  /// [strokeMarks] 当前笔画中的所有 marks
  Future<void> triggerComposite(
    WidgetRef ref, {
    required List<T> strokeMarks,
    bool force = false,
  }) async {
    if (compositing) return;
    final newCount = strokeMarks.length - compositedCount;
    if (!force && newCount < _kCompositeBatchSize) return;
    compositing = true;

    final allNew = strokeMarks.sublist(compositedCount);
    final source = getGeometry().source;
    final validMarks = allNew.where((m) {
      return !isMarkSourceFullyOOB(
        sourceX: m.source.dx,
        sourceY: m.source.dy,
        radius: m.radius,
        imageWidth: source.width.toDouble(),
        imageHeight: source.height.toDouble(),
      );
    }).toList();

    if (validMarks.isNotEmpty) {
      // overlay 自己的笔画预览（F5，阶段 7 删除），不属于渲染图
      final shaders = ref.read(shaderRegistryProvider).value;
      final shaderId = ShaderId.brush(shaderKey);
      final shader = shaders != null && shaders.has(shaderId)
          ? shaders.shader(shaderId)
          : null;
      final src =
          compositedImage ??
          ref.read(developOutputProvider) ??
          getSourceImage();
      if (src == null) {
        compositedCount += allNew.length;
        compositing = false;
        onNeedsRebuild();
        return;
      }
      final base = src.clone();
      if (shader != null) {
        try {
          final result = await _runCompositePass(
            base: base,
            marks: validMarks,
            shader: shader,
          );
          if (!isMounted()) {
            result.dispose();
            compositedCount += allNew.length;
            compositing = false;
            return;
          }
          disposeComposited();
          compositedImage = result;
          compositedCount += allNew.length;
        } catch (e) {
          debugPrint('$logTag composite failed: $e');
          disposeComposited();
          compositedCount = 0; // 失败时重置，确保下次从 base 全量重试
        } finally {
          // clone 的生命周期仅限于本次 GPU pass
          try {
            base.dispose();
          } catch (_) {}
        }
      }
    } else {
      compositedCount += allNew.length;
    }
    compositing = false;
    onNeedsRebuild();
  }

  Future<ui.Image> _runCompositePass({
    required ui.Image base,
    required List<T> marks,
    required ui.FragmentShader shader,
  }) async {
    final count = marks.length.clamp(0, 128);
    final tex = await encodeMarksToTexture(
      count: count,
      maxSpots: 128,
      getMarkFloats: (i) => [
        marks[i].source.dx,
        marks[i].source.dy,
        marks[i].target.dx,
        marks[i].target.dy,
        marks[i].radius,
        marks[i].hardness,
      ],
    );
    try {
      // History Brush shader 固定 3 sampler（uImage / uHistory / uSpotData）
      // 其他画笔 shader 固定 2 sampler（uImage / uSpotData）
      // 通过 getHistorySourceImage 是否为 null 区分——不是返回值，是回调本身
      final samplers = getHistorySourceImage != null
          ? <ui.Image>[base, getHistorySourceImage!() ?? base, tex]
          : <ui.Image>[base, tex];

      return await runSingleShaderPass(
        shader: shader,
        outputWidth: base.width,
        outputHeight: base.height,
        samplers: samplers,
        setUniforms: (s) {
          s.setFloat(0, base.width.toDouble());
          s.setFloat(1, base.height.toDouble());
          s.setFloat(2, count.toDouble());
          s.setFloat(3, tex.width.toDouble());
        },
      );
    } finally {
      tex.dispose();
    }
  }
}
