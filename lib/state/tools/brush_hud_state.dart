import 'dart:ui' show Offset;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 画面上的提示说什么：画笔现在的大小、硬度，或者历史画笔还没有源
enum BrushHudKind { size, hardness, noSource }

@immutable
class BrushHudNotice {
  final BrushHudKind kind;

  /// [BrushHudKind.noSource]：落点，照片上的一点（画笔 overlay 的本地坐标）
  final Offset? at;

  // ignore: prefer_const_constructors_in_immutables
  BrushHudNotice(this.kind, [this.at]);
}

/// 画面上的画笔提示（`BrushHud`）由谁触发：键、右键拖动、面板的滑块，改完大小、硬度之后各自调用。设置自己变了
/// （换工具、读设置）不出提示，所以提示不监听设置
class BrushHudNotifier extends Notifier<BrushHudNotice?> {
  @override
  BrushHudNotice? build() => null;

  void size() => state = BrushHudNotice(BrushHudKind.size);
  void hardness() => state = BrushHudNotice(BrushHudKind.hardness);

  /// 在 [at] 画了一下，可是没有历史源
  void noSource(Offset at) => state = BrushHudNotice(BrushHudKind.noSource, at);

  /// 马上收起（落笔）
  void hide() {
    if (state != null) state = null;
  }
}

final brushHudProvider = NotifierProvider<BrushHudNotifier, BrushHudNotice?>(BrushHudNotifier.new);
