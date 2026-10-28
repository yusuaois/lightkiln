// 透视「水平 / 垂直」滑块（阶段 3，§3.5.6）
//
// 1. 滑块生成真正的梯形：只收窄一条边，收拢的竖线 / 横线在输出里变平行；
// 2. 滑块值 ↔ 四角往返；源四边形始终在原图内（不采样原图以外）；
// 3. 已保存的四角照原样渲染：旧版本「按轴缩放」形状读回后是自定义四角，四角和 JSON 不变；
// 4. 自定义四角上拖滑块，替换为纯梯形。

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/core/models/geometry_adapter.dart';
import 'package:e4pix/core/models/perspective_params.dart';

const int kW = 600, kH = 400;

GeometryChain chainOf(PerspectiveParams p) =>
    AdjustmentParams(perspective: p).geometryChain(kW, kH);

/// 旧版本滑块生成的四角（按轴缩放）
PerspectiveParams legacyAxisScale({double h = 0, double v = 0}) {
  final hOff = (h / 60 * 0.5).clamp(-0.5, 0.5);
  final vOff = (v / 60 * 0.5).clamp(-0.5, 0.5);
  return PerspectiveParams(
    topLeftX: -hOff,
    topRightX: hOff,
    bottomLeftX: -hOff,
    bottomRightX: hOff,
    topLeftY: -vOff,
    topRightY: -vOff,
    bottomLeftY: vOff,
    bottomRightY: vOff,
  );
}

void main() {
  group('滑块生成梯形', () {
    test('垂直 > 0：上边内收，向上收拢的竖线在输出里变成竖直', () {
      final p = PerspectiveParams.fromKeystone(vertical: 30);
      final chain = chainOf(p);
      // 源图里一条向上收拢的线：从左下角 (0, H) 到上边内收点
      final inset = p.topLeftX * kW;
      expect(inset, greaterThan(0));
      final top = chain.perspective.fwd(Vec2(inset, 0))!;
      final bottom = chain.perspective.fwd(const Vec2(0, kH * 1.0))!;
      expect(top.x, closeTo(0, 1e-9));
      expect(bottom.x, closeTo(0, 1e-9));
      // 线上的中点也落在 x = 0（直线仍是直线）
      final mid = chain.perspective.fwd(Vec2(inset / 2, kH / 2))!;
      expect(mid.x, closeTo(0, 1e-9));
      // 下边不动
      expect(p.bottomLeftX, 0);
      expect(p.bottomRightX, 0);
    });

    test('垂直 < 0 收下边，水平 > 0 收右边，水平 < 0 收左边', () {
      final down = PerspectiveParams.fromKeystone(vertical: -30);
      expect((down.topLeftX, down.bottomLeftX, down.bottomRightX), (0, 0.125, -0.125));
      final right = PerspectiveParams.fromKeystone(horizontal: 30);
      expect((right.topRightY, right.bottomRightY, right.topLeftY), (0.125, -0.125, 0));
      final left = PerspectiveParams.fromKeystone(horizontal: -30);
      expect((left.topLeftY, left.bottomLeftY, left.topRightY), (0.125, -0.125, 0));
    });

    test('滑块值 ↔ 四角往返；源四边形始终在原图内', () {
      for (var h = -60.0; h <= 60; h += 7.5) {
        for (var v = -60.0; v <= 60; v += 7.5) {
          final p = PerspectiveParams.fromKeystone(horizontal: h, vertical: v);
          final k = p.keystone;
          expect(k, isNotNull, reason: 'h=$h v=$v');
          expect(k!.horizontal, closeTo(h, 1e-9));
          expect(k.vertical, closeTo(v, 1e-9));
          expect(p.isCustom, isFalse);
          for (final q in p.sourceQuad) {
            expect(q.x, inInclusiveRange(0, 1), reason: 'h=$h v=$v');
            expect(q.y, inInclusiveRange(0, 1), reason: 'h=$h v=$v');
          }
          // 往返到 JSON 后仍是同一组滑块值
          final back = PerspectiveParams.fromJson(
            jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>,
          );
          expect(back, p);
          expect(back.currentHorizontal(), closeTo(h, 1e-9));
          expect(back.currentVertical(), closeTo(v, 1e-9));
        }
      }
    });

    test('恒等不是自定义四角，滑块为 0；不写出 -0.0', () {
      expect(PerspectiveParams.identity.isCustom, isFalse);
      expect(PerspectiveParams.identity.keystone, (horizontal: 0.0, vertical: 0.0));
      for (final p in [
        PerspectiveParams.fromKeystone(vertical: 10),
        PerspectiveParams.fromKeystone(horizontal: -10),
      ]) {
        for (final e in p.toJson().entries) {
          final v = e.value as double;
          expect(v == 0 && v.isNegative, isFalse, reason: '${e.key} 是 -0.0');
        }
      }
    });
  });

  group('已保存的四角照原样渲染', () {
    test('旧版本「按轴缩放」形状读回后是自定义四角，四角和 JSON 不变', () {
      for (final (h, v) in [(60.0, 0.0), (0.0, 60.0), (-30.0, 20.0), (12.5, -45.0)]) {
        final old = legacyAxisScale(h: h, v: v);
        final json = jsonEncode(old.toJson());
        final back = PerspectiveParams.fromJson(
          jsonDecode(json) as Map<String, dynamic>,
        );
        expect(back.isCustom, isTrue, reason: 'h=$h v=$v');
        expect(back.currentHorizontal(), 0);
        expect(back.currentVertical(), 0);
        expect(jsonEncode(back.toJson()), json);
        // 渲染只看四角：与原来同一个单应
        expect(
          chainOf(back).perspectiveShaderMatrix(),
          chainOf(old).perspectiveShaderMatrix(),
        );
      }
    });

    test('任意四角（非滑块形状）是自定义四角', () {
      const p = PerspectiveParams(topLeftX: 0.05, topRightY: 0.02);
      expect(p.isCustom, isTrue);
      expect(PerspectiveParams.fromKeystone(vertical: 20).copyWith(bottomLeftX: 0.01).isCustom, isTrue);
    });

    test('在自定义四角上拖滑块：替换为纯梯形，另一个滑块从 0 开始', () {
      final old = legacyAxisScale(h: 30, v: 20);
      final p = old.withVerticalKeystone(15);
      expect(p.isCustom, isFalse);
      expect(p.currentVertical(), closeTo(15, 1e-9));
      expect(p.currentHorizontal(), 0);
      expect(p, PerspectiveParams.fromKeystone(vertical: 15));
    });
  });
}
