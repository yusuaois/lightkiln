// 预览缩放的算法：1:1、上限、档位、以某点为中心、换预览区、对齐物理像素
import 'dart:math' as math;

import 'package:e4pix/core/geometry/preview_zoom.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

PreviewFrame frame(Size viewport, Size output, double dpr) => PreviewFrame(
  viewport: viewport,
  display: applyBoxFit(BoxFit.contain, output, viewport).destination,
  output: output,
  dpr: dpr,
);

/// 预览区里的 [p] 看到的是画面上的哪一点（0..1）
Offset seen(PreviewFrame f, Matrix4 m, Offset p) {
  final s = m.getMaxScaleOnAxis();
  final t = m.getTranslation();
  final d = f.display, v = f.viewport;
  return Offset(
    ((p.dx - t.x) / s - (v.width - d.width) / 2) / d.width,
    ((p.dy - t.y) / s - (v.height - d.height) / 2) / d.height,
  );
}

void expectInside(PreviewFrame f, Matrix4 m, {String? reason}) {
  final s = m.getMaxScaleOnAxis();
  final t = m.getTranslation();
  expect(t.x, inInclusiveRange(-(s - 1) * f.viewport.width - 1e-6, 1e-6), reason: reason);
  expect(t.y, inInclusiveRange(-(s - 1) * f.viewport.height - 1e-6, 1e-6), reason: reason);
}

void main() {
  const phone = Size(1080 / 2.75, 1600 / 2.75);

  test('1:1 和上限：手机竖着看 6000、9504 宽的照片，Windows 三种缩放，小图', () {
    // 手机：画面宽 1080 个物理像素
    final p24 = frame(phone, const Size(6000, 4000), 2.75);
    expect(p24.oneToOne, closeTo(6000 / 1080, 1e-9));
    expect(p24.maxZoom, closeTo(8 * 6000 / 1080, 1e-9));
    final p61 = frame(phone, const Size(9504, 6336), 2.75);
    expect(p61.oneToOne, closeTo(8.8, 1e-9));
    expect(p61.maxZoom, closeTo(70.4, 1e-9));
    expect(p61.ratioOf(p61.maxZoom), closeTo(8, 1e-9));

    for (final dpr in [1.0, 1.25, 1.5]) {
      final f = frame(Size(1500 / dpr, 1000 / dpr), const Size(6000, 4000), dpr);
      expect(f.oneToOne, closeTo(4, 1e-9), reason: '$dpr');
      expect(f.maxZoom, closeTo(32, 1e-9), reason: '$dpr');
    }

    // 800 宽的小图放在 1600 宽的预览区里：1:1 比适应窗口小，上限还是适应窗口的 8 倍
    final small = frame(const Size(1600, 1200), const Size(800, 600), 1);
    expect(small.oneToOne, 0.5);
    expect(small.maxZoom, 8);
    expect(small.ratioOf(8), 16);

    // 不知道输出尺寸
    const none = PreviewFrame(viewport: Size(400, 400), display: Size(400, 300), dpr: 3);
    expect(none.oneToOne, isNull);
    expect(none.maxZoom, 8);
    expect(none.ratioOf(2), isNull);
    expect(none.isWholeRatio(2), isFalse);
  });

  test('一档一档放大、缩小：每一档都停到，两头是适应窗口和上限', () {
    // 适应窗口是 25 %
    final f = frame(const Size(1500, 1000), const Size(6000, 4000), 1);
    List<int> walk(double from, double Function(double) next) {
      final out = <int>[];
      for (var z = from; ;) {
        final n = next(z);
        if (n == z) return out;
        out.add((f.ratioOf(n)! * 100).round());
        z = n;
      }
    }

    expect(walk(1, f.stepUp), [33, 50, 67, 100, 150, 200, 300, 400, 600, 800]);
    expect(walk(f.maxZoom, f.stepDown), [600, 400, 300, 200, 150, 100, 67, 50, 33, 25]);
    // 停在两档之间：到上 / 下最近的一档
    expect(f.ratioOf(f.stepUp(4 * 1.2)), closeTo(1.5, 1e-9));
    expect(f.ratioOf(f.stepDown(4 * 1.2)), closeTo(1, 1e-9));
    // 正好在一档上（带浮点误差）：不会原地不动
    expect(f.ratioOf(f.stepUp(4 * (1 - 1e-9))), closeTo(1.5, 1e-9));

    // 适应窗口在两档之间（40 %）：往下是适应窗口，往上从 50 % 开始
    final g = frame(const Size(2400, 1600), const Size(6000, 4000), 1);
    expect(g.ratioOf(g.stepUp(1)), closeTo(0.5, 1e-9));
    expect(g.stepDown(g.oneToOne! * 0.5), 1);

    // 小图：800 % 以上每档 ×2，到上限为止
    final small = frame(const Size(1600, 1200), const Size(400, 300), 1); // 适应窗口 400 %，上限 3200 %
    expect(small.ratioOf(small.stepUp(1)), 6);
    expect(small.ratioOf(small.stepUp(2)), 16);
    expect(small.ratioOf(small.stepUp(4)), 32);
    expect(small.stepUp(8), 8);
  });

  test('切换：适应窗口 ↔ 1:1；小图是适应窗口 ↔ 2 倍适应窗口', () {
    final f = frame(const Size(1500, 1000), const Size(6000, 4000), 1);
    expect(f.toggled(1), 4);
    expect(f.toggled(4), 1);
    expect(f.toggled(1.5), 1);
    final small = frame(const Size(1600, 1200), const Size(800, 600), 1);
    expect(small.toggled(1), 2);
    expect(small.toggled(2), 1);
  });

  test('显示像素的门槛：200 % 算到了，差一点不算', () {
    final f = frame(const Size(1097.6, 731.7), const Size(6000, 4000), 1.25);
    expect(isPixelZoom(f.ratioOf(f.oneToOne! * 2)!), isTrue);
    expect(isPixelZoom(f.ratioOf(f.oneToOne! * 1.99)!), isFalse);
  });

  test('以指针为中心：那一点在屏幕上不动；在边上时收进边界', () {
    final f = frame(const Size(1500, 1100), const Size(6000, 4000), 1);
    var m = Matrix4.identity();
    const at = Offset(1000, 400);
    final p = seen(f, m, at);
    for (final z in [4.0, 8.0, 32.0, 6.0]) {
      m = f.zoomTo(m, z, at);
      expect(m.getMaxScaleOnAxis(), closeTo(z, 1e-9));
      expect((seen(f, m, at) - p).distance, lessThan(1e-9), reason: '$z');
      expectInside(f, m);
    }
    // 从角上缩小一档：右边、下边不露出来
    m = f.zoomTo(f.zoomTo(Matrix4.identity(), 8, const Offset(1500, 1100)), 2, const Offset(0, 0));
    expectInside(f, m);
    expect(f.zoomTo(m, 0.3, at), Matrix4.identity());
    expect(f.zoomTo(m, 1000, at).getMaxScaleOnAxis(), closeTo(32, 1e-9));
  });

  test('离某处最近的照片上的位置：在照片上时一个数都不变，在黑边上时是最近的那条边、那个角', () {
    // 竖的照片：500×1000 居中，左右各 500
    final f = frame(const Size(1500, 1000), const Size(3000, 6000), 1);
    final fit = Matrix4.identity();
    for (final p in const [Offset(500, 0), Offset(613.7, 401.3), Offset(1000, 1000)]) {
      expect(f.nearestOnPicture(fit, p), p);
    }
    expect(f.nearestOnPicture(fit, const Offset(120, 333.3)), const Offset(500, 333.3));
    expect(f.nearestOnPicture(fit, const Offset(1490, 333.3)), const Offset(1000, 333.3));
    // 放大 4 倍、推到右下：照片的左上角在 (700, 300)
    final m = Matrix4.identity()
      ..translateByDouble(700 - 4 * 500.0, 300, 0, 1)
      ..scaleByDouble(4, 4, 1, 1);
    expect(f.nearestOnPicture(m, const Offset(750, 500)), const Offset(750, 500));
    expect(f.nearestOnPicture(m, const Offset(10, 500)), const Offset(700, 500));
    expect(f.nearestOnPicture(m, const Offset(10, 20)), const Offset(700, 300));
  });

  test('对齐：画面原点的物理坐标是整数，挪动不到一个物理像素，不出边界', () {
    final rnd = math.Random(5);
    for (final dpr in [1.0, 1.25, 1.5, 2.75, 3.0]) {
      final f = frame(const Size(411.3, 702.7), const Size(6000, 4000), dpr);
      for (final origin in [Offset.zero, const Offset(0.4, 56.3), const Offset(217.2, 31.9)]) {
        for (var i = 0; i < 50; i++) {
          final at = Offset(rnd.nextDouble() * 411.3, rnd.nextDouble() * 702.7);
          // 也走到四个角上
          final focal = i < 4 ? Offset(i.isEven ? 0 : 411.3, i < 2 ? 0 : 702.7) : at;
          final m = f.zoomTo(Matrix4.identity(), f.oneToOne! * (1 + i % 3), focal);
          final a = f.align(m, origin);
          final o = f.originOnScreen(a, origin);
          expect(o.dx, closeTo(o.dx.roundToDouble(), 1e-6));
          expect(o.dy, closeTo(o.dy.roundToDouble(), 1e-6));
          expect((a.getTranslation().x - m.getTranslation().x).abs() * dpr, lessThan(1 + 1e-6));
          expect((a.getTranslation().y - m.getTranslation().y).abs() * dpr, lessThan(1 + 1e-6));
          expectInside(f, a);
        }
      }
    }
    // 平移的范围不到一个物理像素：不动
    final f = frame(const Size(400, 300), const Size(401, 300.75), 1);
    final m = f.zoomTo(Matrix4.identity(), 1.0015, const Offset(123, 200));
    expect(f.align(m, const Offset(0.3, 0.3)), m);
  });

  test('整数倍的判断', () {
    final f = frame(phone, const Size(6000, 4000), 2.75);
    final one = f.oneToOne!;
    expect(f.isWholeRatio(one), isTrue);
    expect(f.isWholeRatio(one * 8 * (1 + 1e-9)), isTrue);
    expect(f.isWholeRatio(one * 2.35), isFalse);
    expect(f.isWholeRatio(one / 3), isFalse);
    expect(f.isWholeRatio(1), isFalse);
  });

  group('换到另一个预览区', () {
    const out = Size(6000, 4000);

    test('1:1 进出全屏、转屏、换到缩放比例不同的显示器：还是 1:1，正中是同一点', () {
      final a = frame(const Size(1100, 760), out, 1.25);
      final m = a.zoomTo(Matrix4.identity(), a.oneToOne!, const Offset(700, 300));
      final at = seen(a, m, a.viewport.center(Offset.zero));
      for (final b in [
        frame(const Size(1536, 864), out, 1.25),
        frame(const Size(500, 900), out, 1.25),
        frame(const Size(1375, 950), out, 1),
      ]) {
        final r = b.refit(m, a);
        expect(b.ratioOf(r.getMaxScaleOnAxis()), closeTo(1, 1e-9));
        expect((seen(b, r, b.viewport.center(Offset.zero)) - at).distance, lessThan(1e-9));
        expectInside(b, r);
        final back = a.refit(r, b);
        expect(back.getTranslation().x, closeTo(m.getTranslation().x, 1e-6));
        expect(back.getTranslation().y, closeTo(m.getTranslation().y, 1e-6));
      }
    });

    test('比适应窗口还小：适应窗口；超过新的上限：上限；没有放大：适应窗口', () {
      final a = frame(const Size(600, 400), out, 1);
      final b = frame(const Size(1800, 1200), out, 1);
      expect(b.refit(a.zoomTo(Matrix4.identity(), 2, Offset.zero), a), Matrix4.identity());
      expect(b.refit(Matrix4.identity(), a), Matrix4.identity());
      // 小图的上限是 8 倍适应窗口：预览区缩小之后，原来的大小超过新的上限
      const icon = Size(400, 300);
      final c = frame(const Size(1600, 1200), icon, 1), d = frame(const Size(400, 300), icon, 1);
      final r = d.refit(c.zoomTo(Matrix4.identity(), 8, const Offset(1500, 100)), c);
      expect(r.getMaxScaleOnAxis(), closeTo(8, 1e-9));
      expectInside(d, r);
    });

    test('没变：一个数都不变', () {
      final a = frame(const Size(1100, 760), out, 1.25);
      final m = a.zoomTo(Matrix4.identity(), 3.7, const Offset(123.4, 55.5));
      expect(a.refit(m, frame(const Size(1100, 760), out, 1.25)), m);
    });

    test('一步一步变 50 次再变回来：倍数一样，正中差不到一个物理像素', () {
      final a = frame(const Size(1100, 760), out, 1.25);
      final m = a.zoomTo(Matrix4.identity(), a.oneToOne! * 2, const Offset(700, 300));
      var cur = m, at = a;
      for (var i = 1; i <= 100; i++) {
        final k = i <= 50 ? i : 100 - i;
        final next = frame(Size(1100 - k * 9.0, 760 - k * 5.0), out, 1.25);
        cur = next.refit(cur, at);
        at = next;
      }
      expect(cur.getMaxScaleOnAxis(), closeTo(m.getMaxScaleOnAxis(), 1e-9));
      expect((cur.getTranslation().x - m.getTranslation().x).abs() * 1.25, lessThan(1));
      expect((cur.getTranslation().y - m.getTranslation().y).abs() * 1.25, lessThan(1));
    });
  });
}
