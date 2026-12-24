import 'dart:ui' show Offset;

import 'package:flutter/foundation.dart' show Listenable;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../widgets/preview/brush_cursor.dart' show BrushTip;

/// 画面上挂着的画笔：两个画笔 overlay 各自实现。快捷键这一类要改画笔的地方只问它，不自己判断手里是什么。
///
/// 每一项都在被问的时候现算：overlay 换页面、换工具时是复用的，只读时也还挂着
abstract interface class ActiveBrush {
  /// 手里是一支能改大小的画笔：不是智能选区、主体这样的点选，这一页有画笔，不是只读。还没有取样、没有历史源时也算
  bool get isUsable;

  /// 半径（÷ 输出宽度）和它的范围、硬度（0..1）
  double get radius;
  double get radiusMin;
  double get radiusMax;
  double get hardness;
  void setRadius(double v);
  void setHardness(double v);

  /// 现在的大小、硬度，写法与这支画笔的面板相同
  String get sizeText;
  String get hardnessText;

  /// 画着的光标，没有时为 null。[at] 是照片上的一点（overlay 的本地坐标，不含预览的缩放）；[ring]：是笔刷大小的圈，
  /// 否则是十字
  ({Offset at, bool ring})? get cursor;

  /// [cursor] 的位置、有没有，变了时通知
  Listenable get cursorChanges;

  /// 笔在照片上的 [at]（与 [cursor] 同一种坐标）时的笔尖；落在几何的定义域外时为 null
  BrushTip? tipAt(Offset at);
}

/// overlay 挂上时登记、卸下时撤掉。进出全屏时新的一个先挂上、旧的后卸下，所以认最后登记的那个
class ActiveBrushTarget {
  final _brushes = <ActiveBrush>[];

  void attach(ActiveBrush brush) => _brushes.add(brush);
  void detach(ActiveBrush brush) => _brushes.remove(brush);

  /// 手里的画笔；没有、现在不能用时为 null
  ActiveBrush? get current => _brushes.isNotEmpty && _brushes.last.isUsable ? _brushes.last : null;
}

final activeBrushProvider = Provider<ActiveBrushTarget>((ref) => ActiveBrushTarget());
