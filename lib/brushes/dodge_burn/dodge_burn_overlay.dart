import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/geometry/geometry_chain.dart';
import 'dodge_burn_model.dart';
import '../shared/effect/base_effect_overlay.dart';
import 'dodge_burn_state.dart';

/// 加深减淡覆盖层——Screen/Multiply 混合 + 三色调范围
class DodgeBurnOverlay extends ConsumerStatefulWidget {
  final Size imageDisplaySize;
  final GeometryChain geometry;
  final ui.Image sourceImage;

  const DodgeBurnOverlay({
    super.key,
    required this.imageDisplaySize,
    required this.geometry,
    required this.sourceImage,
  });

  @override
  ConsumerState<DodgeBurnOverlay> createState() => _DodgeBurnOverlayState();
}

class _DodgeBurnOverlayState extends BaseEffectOverlayState<DodgeBurnOverlay> {
  static const _kDodgeColor = Color(0x80FFCC00); // warm gold
  static const _kBurnColor = Color(0x800088FF); // cool blue

  // Widget 属性
  @override
  Size get imageDisplaySize => widget.imageDisplaySize;
  @override
  GeometryChain get geometry => widget.geometry;

  // 画笔配置
  @override
  double get brushNorm => ref.read(dodgeBurnStateProvider).brushRadius / 1000.0;
  @override
  double get hardness => ref.read(dodgeBurnStateProvider).brushHardness;
  @override
  Color get cursorColor {
    return ref.watch(dodgeBurnStateProvider).mode == DodgeBurnMode.dodge
        ? _kDodgeColor
        : _kBurnColor;
  }

  @override
  bool get isActive =>
      ref.watch(dodgeBurnStateProvider).brushMode == DodgeBurnBrushMode.active;

  // 回调
  @override
  void onAddMarkAt(Offset target, double radius, double hardness) {
    ref
        .read(dodgeBurnStateProvider.notifier)
        .addMarkAt(target, radius, hardness);
  }

  @override
  void onAddStrokesBatch(List<Offset> targets, double radius, double hardness) {
    ref
        .read(dodgeBurnStateProvider.notifier)
        .addStrokesBatch(targets, radius, hardness);
  }
}
