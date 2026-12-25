import 'package:flutter/material.dart';

import '../../../../core/document/document.dart';
import '../../../../core/models/rgb_curves.dart';
import '../../../../core/models/tone_curve.dart';
import '../../../../state/providers.dart';
import '../../../../utils/throttler.dart';

// 通道：0 = RGB, 1 = R, 2 = G, 3 = B, 4 = 明度

ToneCurve curveOfChannel(RgbCurves c, int channel) => switch (channel) {
  1 => c.red,
  2 => c.green,
  3 => c.blue,
  4 => c.luminance,
  _ => c.master,
};

RgbCurves withCurveChannel(RgbCurves c, int channel, ToneCurve nc) => switch (channel) {
  1 => c.copyWith(red: nc),
  2 => c.copyWith(green: nc),
  3 => c.copyWith(blue: nc),
  4 => c.copyWith(luminance: nc),
  _ => c.copyWith(master: nc),
};

/// 没有在拖的一下（加点、删点、重置）：直接是一条历史
void editCurve(DocumentNotifier docs, int channel, ToneCurve next) => docs.edit(
  (d) => _withCurve(d, channel, next),
  labelKeys: const ['curve'],
);

EditDocument _withCurve(EditDocument d, int channel, ToneCurve next) => d.copyWith(
  develop: d.develop.copyWith(curves: withCurveChannel(d.develop.curves, channel, next)),
);

/// 拖曲线上的一个点。从按中它到松手是一个事务、一个通道；这个事务没了（换了照片、撤销了、别处写了文档），
/// 剩下的拖动不写
class CurvePointDrag {
  CurvePointDrag(this._docs, this._scheduler);

  final DocumentNotifier _docs;
  final RenderScheduler _scheduler;
  final _throttle = Throttler<ToneCurve>();
  ({int tx, int point, int channel})? _held;

  /// [point] 为 null（没按中点）时不开始
  void start(int? point, int channel) {
    end();
    if (point == null) return;
    final tx = _docs.begin(labelKeys: const ['curve']);
    if (tx == null) return;
    _held = (tx: tx, point: point, channel: channel);
    _scheduler.handleDragBegan();
  }

  /// [curve] 是现在画着的那条
  void update(Offset local, Size size, ToneCurve curve) {
    final next = handlePanUpdate(local, size, curve, _held?.point);
    if (next != null) _throttle.throttle(next, _write);
  }

  void _write(ToneCurve next) {
    final held = _held;
    if (held == null) return;
    if (!_docs.previewIn(held.tx, (d) => _withCurve(d, held.channel, next))) _release();
  }

  /// 松手、被取消、换通道之前
  void end() {
    _throttle.flush(_write);
    final held = _held;
    if (held == null) return;
    _docs.commitIn(held.tx);
    _release();
  }

  /// 控件卸载时（在它的 dispose 里）
  void dispose() {
    final held = _held;
    if (held != null) {
      _docs.commitAfterUnmount(held.tx);
      _release();
    }
    _throttle.dispose();
  }

  void _release() {
    _held = null;
    _throttle.cancel();
    _scheduler.handleDragEnded();
  }
}

// 坐标转换与手势计算

/// 局部像素坐标 → 归一化 [0,1] 空间
Offset2 toNorm(Offset local, Size size) => Offset2(
  (local.dx / size.width).clamp(0.0, 1.0),
  (1 - local.dy / size.height).clamp(0.0, 1.0),
);

/// 归一化点 → 像素坐标
Offset toScreen(Offset2 p, Size size) =>
    Offset(p.x * size.width, (1 - p.y) * size.height);

/// 命中测试：返回 [local] 处最近的控制点索引，否则 null
int? hitTest(
  Offset local,
  Size size,
  ToneCurve curve, {
  double hitRadius = 22.0,
}) {
  for (int i = 0; i < curve.points.length; i++) {
    if ((toScreen(curve.points[i], size) - local).distance < hitRadius) {
      return i;
    }
  }
  return null;
}

/// 点击添加控制点，返回新的 [ToneCurve]；命中已有控制点则返回 null
ToneCurve? handleTapUp(Offset local, Size size, ToneCurve curve) {
  if (hitTest(local, size, curve) != null) return null;
  final n = toNorm(local, size);
  final pts = [...curve.points, Offset2(n.x, n.y)]
    ..sort((a, b) => a.x.compareTo(b.x));
  return ToneCurve(pts);
}

/// 拖拽移动控制点，返回新的 [ToneCurve]；[dragIndex] 为 null、曲线已经没有这个点时返回 null
ToneCurve? handlePanUpdate(
  Offset local,
  Size size,
  ToneCurve curve,
  int? dragIndex,
) {
  if (dragIndex == null || dragIndex >= curve.points.length) return null;
  final n = toNorm(local, size);
  final pts = [...curve.points];
  final isFirst = dragIndex == 0, isLast = dragIndex == pts.length - 1;
  double nx;
  if (isFirst) {
    nx = 0.0;
  } else if (isLast) {
    nx = 1.0;
  } else {
    // 两边横向相距不到 0.02 时左右没有地方可去，只上下动
    final from = pts[dragIndex - 1].x + 0.01, to = pts[dragIndex + 1].x - 0.01;
    nx = from <= to ? n.x.clamp(from, to) : pts[dragIndex].x;
  }
  pts[dragIndex] = Offset2(nx, n.y);
  return ToneCurve(pts);
}

/// 长按删除控制点，返回新的 [ToneCurve]；不可删除首尾控制点
ToneCurve? handleLongPress(Offset local, Size size, ToneCurve curve) {
  final hit = hitTest(local, size, curve);
  if (hit == null || hit == 0 || hit == curve.points.length - 1) return null;
  final pts = [...curve.points]..removeAt(hit);
  return ToneCurve(pts);
}
