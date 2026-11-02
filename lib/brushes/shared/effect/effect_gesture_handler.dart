import 'package:flutter/material.dart';

import '../../../utils/path_brush_tracker.dart';

/// 效果画笔手势与笔画状态管理器
class EffectGestureHandler {
  EffectGestureHandler({required this.onAddMark, required this.onAddStroke});

  /// 点击添加单个标记
  final void Function(Offset target, double radius, double hardness) onAddMark;

  /// 笔画结束批量提交采样点
  final void Function(List<Offset> targets, double radius, double hardness)
  onAddStroke;

  PathBrushTracker? _tracker;
  final List<Offset> _strokePoints = [];
  Offset? _pendingTap;

  /// 是否正在绘制
  bool get isPainting => _tracker != null;

  /// 当前笔画点快照
  List<Offset> get strokePoints => List<Offset>.from(_strokePoints);

  /// 按下：只记下位置，抬起时（[tapUp]）才放点；变成拖动时由 [panStart] 丢弃。
  ///
  /// onTapDown 要等 100 ms 按压超时才触发，快速拖动时根本不触发。以前在这里直接放点，
  /// 慢拖（按住片刻再移动）会在笔画起点多一个点，快拖不会（S8 B1 同一类问题）
  void tapDown(Offset pos) => _pendingTap = pos;

  /// 抬起：手势是一次点击，放下按下时记的单点
  void tapUp(double radius, double hardness) {
    final pos = _pendingTap;
    _pendingTap = null;
    if (pos != null) onAddMark(pos, radius, hardness);
  }

  /// 开始新笔画
  void panStart(Offset pos) {
    _pendingTap = null;
    _strokePoints.clear();
    _strokePoints.add(pos);
    _tracker = PathBrushTracker(spacing: 0.005);
    _tracker!.start(pos);
  }

  /// 延伸当前笔画
  void panUpdate(Offset pos) {
    final t = _tracker;
    if (t == null) return;
    for (final sampled in t.move(pos)) {
      _strokePoints.add(sampled);
    }
  }

  /// 结束笔画并提交
  void panEnd(double radius, double hardness) {
    final t = _tracker;
    if (t != null) {
      for (final sampled in t.end()) {
        _strokePoints.add(sampled);
      }
    }
    if (_strokePoints.isNotEmpty) {
      onAddStroke(List<Offset>.from(_strokePoints), radius, hardness);
    }
    _strokePoints.clear();
    _tracker = null;
  }

  /// 取消笔画并丢弃
  void panCancel() {
    _strokePoints.clear();
    _tracker = null;
  }
}
