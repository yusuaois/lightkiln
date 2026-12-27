import 'package:lightkiln/core/models/tone_curve.dart';
import 'package:lightkiln/widgets/develop/sections/light/curve_gesture_utils.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const size = Size(200, 200);

  /// Drags point [index] of [xs] to ([x], [y]).
  Offset2 drag(List<double> xs, int index, double x, double y) {
    final curve = ToneCurve([for (final at in xs) Offset2(at, at)]);
    return handlePanUpdate(toScreen(Offset2(x, y), size), size, curve, index)!.points[index];
  }

  test('a point cannot be dragged past its neighbors', () {
    expect(drag([0, 0.4, 0.8, 1], 1, 0.95, 0.5).x, closeTo(0.79, 1e-9));
    expect(drag([0, 0.4, 0.8, 1], 2, 0.1, 0.5).x, closeTo(0.41, 1e-9));
  });

  test('with less than 0.02 between the neighbors, a point still moves vertically but not sideways', () {
    for (final xs in const [
      [0.0, 0.500, 0.505, 0.515, 1.0],
      [0.0, 0.500, 0.500, 0.500, 1.0],
    ]) {
      final to = drag(xs, 2, 0.9, 0.25);
      expect(to.x, xs[2]);
      expect(to.y, closeTo(0.25, 1e-9));
    }
  });

  test('the first and last points move only vertically', () {
    expect(drag([0, 0.5, 1], 0, 0.3, 0.2).x, 0);
    expect(drag([0, 0.5, 1], 2, 0.3, 0.2).x, 1);
  });
}
