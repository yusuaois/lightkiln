// 只依赖 uniform 的商在 Dart 里算（`lib/render/float32.dart`；阶段 6 审查的收尾，第 13 项和它的同类）。
//
// GPU 上的 `a / b` 不是精确舍入的除法（手机的 Adreno、开发机的 Windows GPU 上像 a·rcp(b)，约 15% 的除数上差一个
// 末位），主机的软件光栅化器是精确的。原来在 shader 里除的几处（warp 的比例、局部的饱和度 / 自然饱和度、降噪的
// 1 / (2σ²)）改成这里算好的 uniform；除数只有两三个值的（warp 和颗粒在足迹里取样点的间距）在 shader 里直接写成
// 常数。这里核对：算出来的就是「float32 的精确舍入的商」，也就是除法精确的后端原来在 shader 里得到的那个数
// （主机上的像素因此一个都不变），以及各处的特殊值。
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/registry/local_params.dart';
import 'package:e4pix/render/develop_uniforms.dart';
import 'package:e4pix/render/float32.dart';

/// 参照：用 Float32List 逐步算（每一步都舍入成 float32）
final _r = Float32List(3);
double _divRef(double a, double b) {
  _r[0] = a;
  _r[1] = b;
  _r[2] = _r[0] / _r[1];
  return _r[2];
}

void main() {
  test('f32 / f32Div / f32Mul：先舍入成 float32，再做精确舍入的运算', () {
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
    expect(f32(0.1), isNot(0.1), reason: '0.1 不是 float32 的数');
    expect(f32(0.5), 0.5);
    // 这次的毛病：a·rcp(b)（倒数精确舍入、再乘）在这些除数上不等于精确舍入的商
    for (final w in const [6048.0, 4024.0, 7952.0]) {
      expect(f32Div(w, w), 1.0);
      expect(f32Mul(w, f32Div(1, w)), isNot(1.0), reason: '$w');
    }
    var off = 0;
    for (var w = 1; w <= 16384; w++) {
      if (f32Mul(w.toDouble(), f32Div(1, w.toDouble())) != 1.0) off++;
    }
    expect(off / 16384, closeTo(0.145, 0.01), reason: '约 15% 的宽度上 w·(1 / w) ≠ 1');
  });

  test('降噪的 1 / (2σ²)：与 shader 原来的算式（σ 下限 1e-4，(2·σ)·σ，取倒数）逐步相同', () {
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
    expect(f32Inv2Sigma2(0), ref(0), reason: 'σ = 0：按下限 1e-4 算，不是无穷大');
    expect(f32Inv2Sigma2(0).isFinite, isTrue);
    expect(f32Inv2Sigma2(0.5), 2.0);
  });

  test('取样点的间距 1 / n 在 shader 里是常数，不是除法（warp：n = 1、2；颗粒：n = 2、3、4）', () {
    // 除以 1、2、4 的结果与乘 1、0.5、0.25 逐位相同（2 的幂），所以主机上的像素不变；n = 3 只在 LOD 的比例
    // 不是 2 的幂时出现（现在没有这样的层）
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

  test('颗粒：参考比例 = 参考高度（下限 1）÷ 1000，按「乘以 float32 的 0.001」算', () {
    GrainPlacement at(double refHeight) =>
        GrainPlacement(originX: 0, originY: 0, lodScale: 1, refHeight: refHeight);
    _r[0] = 1.0;
    _r[1] = 1000.0;
    _r[2] = _r[0] / _r[1];
    final thousandth = _r[2];
    for (final h in const [1000.0, 1040.0, 4024.0, 6048.0, 3712.0, 2667.0]) {
      _r[0] = h;
      _r[1] = thousandth;
      _r[2] = _r[0] * _r[1];
      expect(at(h).refScale, _r[2], reason: '$h');
    }
    expect(at(0).refScale, thousandth, reason: '参考高度的下限 1');
    expect(kGrainRefHeight, 1000);
    final frag = File('assets/shaders/develop.frag').readAsStringSync();
    expect(frag, contains('* CELL * uGrainRefScale, 0.5);'));
    expect(frag, isNot(contains('uGrainRefHeight')));
  });

  test('局部参数：饱和度、自然饱和度写进 uniform 的是滑块 ÷ 100，其余原样', () {
    final divisors = {
      for (final d in localParamDefs)
        if (d.uniformName != null) d.key: d.uniformDivisor,
    };
    expect(divisors, {'exposure': 1, 'temperatureShift': 1, 'tint': 1, 'saturation': 100, 'vibrance': 100});
    // 除数在 shader 里原来是字面常量（`uSaturation / 100.0`）：主机的软件光栅化器把它编译成「乘以 0.01」，
    // 所以这里也这样算（f32DivByConst）——用精确舍入的商（f32Div）的话，主机上有像素差 1 级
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
    expect(f32DivByConst(30, 100), isNot(f32Div(30, 100)), reason: '30 ÷ 100：乘以倒数与精确的商差一个末位');
    // 不除的：原来的值舍入成 float32（写 uniform 时本来就这样）
    expect(f32DivByConst(0.8, 1), f32(0.8));
    expect(f32DivByConst(-3, 1), -3.0);
  });
}
