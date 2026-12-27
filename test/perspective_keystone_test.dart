// The horizontal and vertical perspective sliders.
//
// 1. They produce a true keystone: one side is narrowed, and converging lines become parallel in
//    the output.
// 2. Slider values ↔ corners round trip, and the source quadrilateral never leaves the photo.
// 3. Saved corners render as they are. The shape of older versions, scaled along an axis, reads
//    back as custom corners with the corners and JSON unchanged.
// 4. Dragging a slider on custom corners replaces them with a pure keystone.

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/models/adjustment_params.dart';
import 'package:lightkiln/core/models/geometry_adapter.dart';
import 'package:lightkiln/core/models/perspective_params.dart';

const int kW = 600, kH = 400;

GeometryChain chainOf(PerspectiveParams p) =>
    AdjustmentParams(perspective: p).geometryChain(kW, kH);

/// Corners produced by the sliders of older versions (scaled along an axis).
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
  group('sliders produce a keystone', () {
    test('vertical > 0 narrows the top, and lines converging upward become vertical in the output', () {
      final p = PerspectiveParams.fromKeystone(vertical: 30);
      final chain = chainOf(p);
      // A line converging upward in the source, from the bottom left corner (0, H) to the narrowed
      // top.
      final inset = p.topLeftX * kW;
      expect(inset, greaterThan(0));
      final top = chain.perspective.fwd(Vec2(inset, 0))!;
      final bottom = chain.perspective.fwd(const Vec2(0, kH * 1.0))!;
      expect(top.x, closeTo(0, 1e-9));
      expect(bottom.x, closeTo(0, 1e-9));
      // The middle of the line is at x = 0 too, so the line stays straight.
      final mid = chain.perspective.fwd(Vec2(inset / 2, kH / 2))!;
      expect(mid.x, closeTo(0, 1e-9));
      // The bottom does not move.
      expect(p.bottomLeftX, 0);
      expect(p.bottomRightX, 0);
    });

    test('vertical < 0 narrows the bottom, horizontal > 0 the right, horizontal < 0 the left', () {
      final down = PerspectiveParams.fromKeystone(vertical: -30);
      expect((down.topLeftX, down.bottomLeftX, down.bottomRightX), (0, 0.125, -0.125));
      final right = PerspectiveParams.fromKeystone(horizontal: 30);
      expect((right.topRightY, right.bottomRightY, right.topLeftY), (0.125, -0.125, 0));
      final left = PerspectiveParams.fromKeystone(horizontal: -30);
      expect((left.topLeftY, left.bottomLeftY, left.topRightY), (0.125, -0.125, 0));
    });

    test('slider values ↔ corners round trip, and the source quadrilateral never leaves the photo', () {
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
          // The same slider values after a round trip through JSON.
          final back = PerspectiveParams.fromJson(
            jsonDecode(jsonEncode(p.toJson())) as Map<String, dynamic>,
          );
          expect(back, p);
          expect(back.currentHorizontal(), closeTo(h, 1e-9));
          expect(back.currentVertical(), closeTo(v, 1e-9));
        }
      }
    });

    test('the identity is not custom corners, both sliders are 0, and -0.0 is not written', () {
      expect(PerspectiveParams.identity.isCustom, isFalse);
      expect(PerspectiveParams.identity.keystone, (horizontal: 0.0, vertical: 0.0));
      for (final p in [
        PerspectiveParams.fromKeystone(vertical: 10),
        PerspectiveParams.fromKeystone(horizontal: -10),
      ]) {
        for (final e in p.toJson().entries) {
          final v = e.value as double;
          expect(v == 0 && v.isNegative, isFalse, reason: '${e.key} is -0.0');
        }
      }
    });
  });

  group('saved corners render as they are', () {
    test('the shape of older versions, scaled along an axis, reads back as custom corners with corners and JSON unchanged', () {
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
        // Rendering depends only on the corners: the same homography as before.
        expect(
          chainOf(back).perspectiveShaderMatrix(),
          chainOf(old).perspectiveShaderMatrix(),
        );
      }
    });

    test('arbitrary corners that no slider produces are custom corners', () {
      const p = PerspectiveParams(topLeftX: 0.05, topRightY: 0.02);
      expect(p.isCustom, isTrue);
      expect(PerspectiveParams.fromKeystone(vertical: 20).copyWith(bottomLeftX: 0.01).isCustom, isTrue);
    });

    test('dragging a slider on custom corners replaces them with a pure keystone, and the other slider starts at 0', () {
      final old = legacyAxisScale(h: 30, v: 20);
      final p = old.withVerticalKeystone(15);
      expect(p.isCustom, isFalse);
      expect(p.currentVertical(), closeTo(15, 1e-9));
      expect(p.currentHorizontal(), 0);
      expect(p, PerspectiveParams.fromKeystone(vertical: 15));
    });
  });
}
