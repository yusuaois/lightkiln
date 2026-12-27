// Quotients of uniforms computed in Dart (`lib/render/float32.dart`).
//
// GPUs do not round `a / b` correctly: many compute a·rcp(b), which is off by one ulp for some
// divisors, while the software rasterizer of the host is exact. Quotients that depend only on
// uniforms (scale of the warp, saturation and vibrance of local adjustments, 1 / (2σ²) of denoise)
// are therefore computed here and passed in; where the divisor has only two or three values
// (spacing of the samples in a footprint, for warp and grain) the shader selects a constant.
//
// The tests check that each helper returns the correctly rounded float32 quotient, the value an
// exact backend would get in the shader, and the special values.
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/registry/local_params.dart';
import 'package:lightkiln/render/float32.dart';

/// Reference: every step goes through a Float32List and is rounded to float32.
final _r = Float32List(3);
double _divRef(double a, double b) {
  _r[0] = a;
  _r[1] = b;
  _r[2] = _r[0] / _r[1];
  return _r[2];
}

void main() {
  test('f32 / f32Div / f32Mul round to float32 first, then compute with correct rounding', () {
    final rnd = math.Random(5);
    for (var i = 0; i < 20000; i++) {
      final a = (rnd.nextDouble() - 0.5) * math.pow(10, rnd.nextInt(9) - 3);
      final b = (rnd.nextDouble() + 1e-3) * math.pow(10, rnd.nextInt(9) - 3);
      expect(f32Div(a, b), _divRef(a, b));
      _r[0] = a;
      _r[1] = b;
      _r[2] = _r[0] * _r[1];
      expect(f32Mul(a, b), _r[2]);
    }
    expect(f32(0.1), isNot(0.1), reason: '0.1 is not a float32 number');
    expect(f32(0.5), 0.5);
    // For these divisors a·rcp(b) (correctly rounded reciprocal, then multiplied) differs from the
    // correctly rounded quotient.
    for (final w in const [6048.0, 4024.0, 7952.0]) {
      expect(f32Div(w, w), 1.0);
      expect(f32Mul(w, f32Div(1, w)), isNot(1.0), reason: '$w');
    }
    var off = 0;
    for (var w = 1; w <= 16384; w++) {
      if (f32Mul(w.toDouble(), f32Div(1, w.toDouble())) != 1.0) off++;
    }
    expect(off / 16384, closeTo(0.145, 0.01), reason: 'w·(1 / w) ≠ 1 for about 15% of the widths');
  });

  test("1 / (2σ²) of denoise follows the shader's steps: σ at least 1e-4, (2·σ)·σ, reciprocal", () {
    double ref(double sigma) {
      _r[0] = sigma;
      _r[1] = 1e-4;
      final s = math.max(_r[0], _r[1]);
      _r[0] = 2.0 * s;
      _r[1] = s;
      _r[2] = _r[0] * _r[1];
      _r[0] = 1.0;
      _r[1] = _r[2];
      _r[2] = _r[0] / _r[1];
      return _r[2];
    }

    final rnd = math.Random(9);
    for (var i = 0; i < 5000; i++) {
      final sigma = rnd.nextDouble() * math.pow(10, rnd.nextInt(5) - 4);
      expect(f32Inv2Sigma2(sigma), ref(sigma));
    }
    expect(f32Inv2Sigma2(0), ref(0), reason: 'σ = 0 uses the minimum 1e-4 and is not infinite');
    expect(f32Inv2Sigma2(0).isFinite, isTrue);
    expect(f32Inv2Sigma2(0.5), 2.0);
  });

  test('the sample spacing 1 / n is a constant in the shader, not a division (warp: n = 1, 2; grain: n = 2, 3, 4)', () {
    // Dividing by 1, 2 and 4 is bit-identical to multiplying by 1, 0.5 and 0.25, which are powers
    // of 2. n = 3 only occurs when the scale of a LOD is not a power of 2.
    for (final x in const [0.5, 1.5, 2.5, 3.5]) {
      expect(f32Div(x, 1), f32Mul(x, 1.0));
      expect(f32Div(x, 2), f32Mul(x, 0.5));
      expect(f32Div(x, 4), f32Mul(x, 0.25));
    }
    final warp = File('assets/shaders/core/geometry_warp.frag').readAsStringSync();
    expect(warp, contains('float invN = uTaps > 1.5 ? 0.5 : 1.0;'));
    expect(warp, contains('+ 0.5) * invN - 0.5;'));
    expect(warp, contains('float inv = invN * invN;'));
    final develop = File('assets/shaders/develop.frag').readAsStringSync();
    expect(develop, contains('int n = int(min(s, 4.0) + 0.5);'));
    expect(develop, contains('float tapStep = n == 2 ? 0.5 : (n == 3 ? 1.0 / 3.0 : 0.25);'));
    expect(develop, contains('+ 0.5) * tapStep - 0.5;'));
  });

  test('local parameters: saturation and vibrance are written as slider ÷ 100, all others unchanged', () {
    final divisors = {
      for (final d in localParamDefs)
        if (d.uniformName != null) d.key: d.uniformDivisor,
    };
    expect(divisors, {'exposure': 1, 'temperatureShift': 1, 'tint': 1, 'saturation': 100, 'vibrance': 100});
    // The divisor stands for a literal constant (`uSaturation / 100.0`), which the host's software
    // rasterizer compiles to a multiplication by 0.01. Use f32DivByConst for the same result; the
    // exact quotient (f32Div) would change some host pixels by 1 level.
    _r[0] = 1.0;
    _r[1] = 100.0;
    _r[2] = _r[0] / _r[1];
    final hundredth = _r[2];
    for (final v in const [-100.0, -20.0, -1.0, 0.0, 7.0, 15.0, 30.0, 100.0]) {
      _r[0] = v;
      _r[1] = hundredth;
      _r[2] = _r[0] * _r[1];
      expect(f32DivByConst(v, 100), _r[2], reason: '$v');
    }
    expect(f32DivByConst(0, 100), 0.0);
    expect(f32DivByConst(30, 100), isNot(f32Div(30, 100)), reason: '30 ÷ 100: multiplying by the reciprocal is one ulp off the exact quotient');
    // Values without a division are rounded to float32, as writing a uniform does anyway.
    expect(f32DivByConst(0.8, 1), f32(0.8));
    expect(f32DivByConst(-3, 1), -3.0);
  });
}
