// 回归测试：01-audit.md §5 P9（autoMask 导向滤波的 guide 尺寸错配）
//
// 管线把裁剪后的输出降到长边 ≤512 作为 autoMask guide（full_pipeline_renderer.dart）。
// 阶段 1 修复前，brush_rasterizer.dart 调 _fastGuidedRefineBuf 时 bbox 的宽高 bw/bh
// 仍是输出像素，只有起点换算到了 guide 空间，于是读错区域、在底部越界；
// 现在先把 bbox 范围的 guide 重采样到输出分辨率再做导向滤波。
//
// 断言写的是应有的契约：
//   1. guide 比输出小时，autoMask 笔画也应正常光栅化（不抛异常）；
//   2. 同一内容的 guide 只是分辨率不同，蒙版结果应基本一致。
// 第 3 条是对照组：guide 与输出同尺寸时不存在错配。

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/models/mask_shape.dart';
import 'package:e4pix/render/brush/brush_rasterizer.dart';

/// guide：左半黑、右半白，竖直边界在 x = 0.5（归一化）。
/// 分辨率 w×h，w 为偶数时降 2 倍是无损的（边界落在偶数像素上）。
Uint8List _edgeGuide(int w, int h) {
  final g = Uint8List(w * h * 4);
  for (int y = 0; y < h; y++) {
    for (int x = 0; x < w; x++) {
      final o = (y * w + x) * 4;
      final v = x < w ~/ 2 ? 0 : 255;
      g[o] = v;
      g[o + 1] = v;
      g[o + 2] = v;
      g[o + 3] = 255;
    }
  }
  return g;
}

Future<Float32List> _maskValues(ui.Image img) async {
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  final px = bd!.buffer.asUint8List();
  final out = Float32List(img.width * img.height);
  for (int i = 0; i < out.length; i++) {
    out[i] = px[i * 4] / 255.0;
  }
  return out;
}

BrushMask _autoStroke(List<Offset> pts, {double radius = 0.05}) => BrushMask(
  strokes: [
    BrushStroke(points: pts, radius: radius, hardness: 0.5, autoMask: true),
  ],
);

void main() {
  // 输出 1200×800（预览拖动档 800、静止档 2400 之间的典型值），
  // guide 按管线规则降到长边 512 → 512×341（这里取能整除的 600×400 → 300×200 对照）
  const outW = 1200, outH = 800;

  group('[P9] 契约：guide 比输出小时 autoMask 仍应正确', () {
    test('靠近图像底部的 autoMask 笔画能正常光栅化（guide 512×341，输出 1200×800）', () async {
      const gW = 512, gH = 341;
      final guide = _edgeGuide(gW, gH);
      // 笔画中心 y = 0.85 → bbox y0 ≈ 620，bh ≈ 121；goy = round(620/800×341) = 264；
      // 264 + 121 = 385 > 341 → 读越界
      final mask = _autoStroke(const [Offset(0.45, 0.85), Offset(0.55, 0.85)]);
      Object? error;
      try {
        final img = await rasterizeBrushMask(
          mask,
          outW,
          outH,
          guideBytes: guide,
          guideWidth: gW,
          guideHeight: gH,
        );
        img.dispose();
      } catch (e) {
        error = e;
      }
      expect(
        error,
        isNull,
        reason:
            '抛出 ${error.runtimeType}: $error\n'
            '（管线在 full_pipeline_renderer.dart:428-430 吞掉异常，该 local 整个不生效）',
      );
    });

    test('同一内容的 guide 换成半分辨率，蒙版应基本不变（不越界的位置）', () async {
      // 两个 guide 内容完全一致（左黑右白，边界在 0.5），分辨率一个 1200×800、一个 600×400
      final full = _edgeGuide(outW, outH);
      final half = _edgeGuide(outW ~/ 2, outH ~/ 2);
      // 笔画放在上方的黑色一侧、半径刚好越过黑白边界（输出 x=600）：
      // 参考色 = 黑，autoMask 应把蒙版收在边界左侧。
      // 正确实现里两种 guide 看到的边界都在输出 x=600；错配时半分辨率 guide
      // 被按输出像素步长读取，边界会出现在 bbox 内的错误位置。
      final mask = _autoStroke(const [Offset(0.40, 0.15), Offset(0.46, 0.15)]);
      final a = await rasterizeBrushMask(
        mask,
        outW,
        outH,
        guideBytes: full,
        guideWidth: outW,
        guideHeight: outH,
      );
      final b = await rasterizeBrushMask(
        mask,
        outW,
        outH,
        guideBytes: half,
        guideWidth: outW ~/ 2,
        guideHeight: outH ~/ 2,
      );
      final va = await _maskValues(a);
      final vb = await _maskValues(b);
      a.dispose();
      b.dispose();
      double maxDiff = 0, sumDiff = 0;
      int n = 0, maxAt = -1;
      for (int i = 0; i < va.length; i++) {
        if (va[i] == 0 && vb[i] == 0) continue;
        final d = (va[i] - vb[i]).abs();
        if (d > maxDiff) {
          maxDiff = d;
          maxAt = i;
        }
        sumDiff += d;
        n++;
      }
      final mean = n == 0 ? 0 : sumDiff / n;
      final where = maxAt < 0 ? '-' : '(${maxAt % outW}, ${maxAt ~/ outW})';
      // ignore: avoid_print
      print(
        '[P9] 半分辨率 guide vs 全分辨率 guide：平均差 ${mean.toStringAsFixed(4)}，'
        '最大差 ${maxDiff.toStringAsFixed(3)} 位于输出像素 $where，参与像素 $n',
      );
      // 两个 guide 是同一条阶跃边（半分辨率版是无损 2× 降采样），正确实现下
      // 导向滤波看到的边界位置相同，结果应几乎一致
      expect(
        maxDiff,
        lessThan(0.1),
        reason:
            '最大差 ${maxDiff.toStringAsFixed(3)} 位于 $where，平均差 ${mean.toStringAsFixed(4)}'
            '（只差在 guide 分辨率；差异集中在真实边界 x=600 附近，说明错配后导向滤波'
            '在那里读到的是另一块 guide，收边退化成盒式模糊）',
      );
    });
  });

  group('[P9] 对照：guide 与输出同尺寸', () {
    test('底部同一笔画在 guide = 输出尺寸时正常光栅化', () async {
      final guide = _edgeGuide(outW, outH);
      final mask = _autoStroke(const [Offset(0.45, 0.85), Offset(0.55, 0.85)]);
      final img = await rasterizeBrushMask(
        mask,
        outW,
        outH,
        guideBytes: guide,
        guideWidth: outW,
        guideHeight: outH,
      );
      expect(img.width, outW);
      img.dispose();
    });
  });
}
