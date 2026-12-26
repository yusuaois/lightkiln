import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/color/color_distance.dart';
import '../../core/document/document.dart';
import '../../render/graph/v2/mask_fold.dart';
import '../document/document_state.dart';
import '../render/viewport_render_state.dart';
import 'color_picker_state.dart';
import 'crop_state.dart';
import 'develop_tool_state.dart';
import 'local_state.dart';

/// 在照片上取样：给哪个局部调整的哪个蒙版组件取
@immutable
class ComponentSampleTarget {
  final NodeId local, component;
  const ComponentSampleTarget(this.local, this.component);

  @override
  bool operator ==(Object other) =>
      other is ComponentSampleTarget && other.local == local && other.component == component;

  @override
  int get hashCode => Object.hash(local, component);
}

/// 取到亮度 [y]（0–1）之后的明亮度范围：两端是 y ± 0.10（收在 0–1），羽化 0.10。y 先取整到 0.01，三个数都是
/// 0.01 的整数倍；和组件原来的曲线无关
LumCustomCurve sampledLumRange(double y) {
  final c = (y.clamp(0.0, 1.0) * 100).round();
  return LumCustomCurve(lo: math.max(0, c - 10) / 100, hi: math.min(100, c + 10) / 100, feather: 0.10);
}

/// 取到的平均色 [rgb]（编码值）加在颜色范围 [c] 的颜色后面，每个分量取到四位小数；已经满了就原样
ColorRangeComponent withSampledColor(ColorRangeComponent c, ({double r, double g, double b}) rgb) {
  if (c.samples.length >= kColorRangeMaxSamples) return c;
  double round(double v) => (v.clamp(0.0, 1.0) * 1e4).round() / 1e4;
  return c.copyWith(
    samples: [
      ...c.samples,
      [round(rgb.r), round(rgb.g), round(rgb.b)],
    ],
  );
}

/// 取到的平均色 [rgb]（编码值）写进组件 [c]；不能取样的、已经取满的组件原样（同一个对象）
MaskComponent applySampledColor(MaskComponent c, ({double r, double g, double b}) rgb) => switch (c) {
  LuminanceRangeComponent() => c.copyWith(curve: sampledLumRange(MaskFoldItem.luminance(rgb.r, rgb.g, rgb.b))),
  ColorRangeComponent() => withSampledColor(c, rgb),
  _ => c,
};

/// 在照片上取样的开关：开着时是正在取的那个组件，否则为 null。
///
/// 开着时照片上只能取样（没有画笔，手柄不能拖）；取一次、写进文档之后自己关掉。和顶栏的取色器只能开一个。
/// 照片、选中的局部调整或组件换了，组件没了，文档变成只读，离开局部调整页，进裁剪：关掉，回来时不会还开着
class ComponentSampleNotifier extends Notifier<ComponentSampleTarget?> {
  /// 每按下一次、每关一次加一：读数回来时不是最新的那一次就不写
  int _seq = 0;

  @override
  ComponentSampleTarget? build() {
    ref.listen(documentProvider.select((s) => s.path), (_, _) => close());
    ref.listen(documentProvider.select((s) => s.readOnly), (_, readOnly) {
      if (readOnly) close();
    });
    ref.listen(documentProvider.select((s) => s.doc), (_, doc) {
      final t = state;
      if (t != null && doc?.localById(t.local)?.componentById(t.component) == null) close();
    });
    ref.listen(selectedLocalIdProvider, (_, _) => close());
    ref.listen(selectedComponentIdProvider, (_, _) => close());
    ref.listen(developToolProvider, (_, _) => close());
    ref.listen(cropEditModeProvider, (_, on) {
      if (on) close();
    });
    ref.listen(colorPickerModeProvider, (_, on) {
      if (on) close();
    });
    return null;
  }

  /// 点「取样」：开着的就是这个组件时关掉，否则给它开（顶栏的取色器跟着关）
  void toggle(NodeId local, NodeId component) {
    final target = ComponentSampleTarget(local, component);
    if (state == target) return close();
    _seq++;
    ref.read(colorPickerModeProvider.notifier).set(false);
    state = target;
  }

  void close() {
    _seq++;
    if (state != null) state = null;
  }

  /// 照片上又按下了：还没回来的读数作废
  void pressed() => _seq++;

  /// 在 L0 输出空间的点 [at] 取一次：读数回来之后写进组件（一条历史），然后关掉。读数回来之前一直开着；这期间
  /// 又按下、关掉、换了照片、文档成了只读，或者读不到，都不写
  Future<void> take(ui.Offset at) async {
    final target = state;
    if (target == null) return;
    final path = ref.read(documentProvider).path;
    final seq = ++_seq;
    final rgb = await ref.read(viewportRenderProvider.notifier).sampleDeveloped(at);
    if (rgb == null || !ref.mounted || seq != _seq || state != target) return;
    final now = ref.read(documentProvider);
    if (now.readOnly || now.path != path) return;
    ref
        .read(documentProvider.notifier)
        .apply(
          (d) =>
              d.updateLocal(target.local, (l) => l.updateComponent(target.component, (c) => applySampledColor(c, rgb))),
          labelKeys: const ['local'],
        );
    close();
  }
}

final componentSampleProvider = NotifierProvider<ComponentSampleNotifier, ComponentSampleTarget?>(
  ComponentSampleNotifier.new,
);
