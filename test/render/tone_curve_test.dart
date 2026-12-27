// 影调曲线（lib/render/tone_curve.dart，shader 审计 E2、E3、Q3、Q4）的纯 Dart 测试
//
// 单调性是构造保证的（每一段的负方向幅度按最小斜率选），这里兜底：在线性亮度 [0, 1.5]（以及曝光推高后
// 的 [1.5, 32]）上扫描五个滑块的端点组合，按 shader 的同一种查表（ToneCurve.apply）断言输出不减。
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/render/tone_curve.dart';

ToneCurve _curve(List<double> v) =>
    ToneCurve.of(contrast: v[0], highlights: v[1], shadows: v[2], whites: v[3], blacks: v[4]);

/// [values] 的 5 维笛卡尔积
Iterable<List<double>> _combos(List<double> values) sync* {
  for (final a in values) {
    for (final b in values) {
      for (final c in values) {
        for (final d in values) {
          for (final e in values) {
            yield [a, b, c, d, e];
          }
        }
      }
    }
  }
}

const _names = ['对比度', '高光', '阴影', '白色', '黑色'];

String _label(List<double> v) => [
  for (var i = 0; i < 5; i++)
    if (v[i] != 0) '${_names[i]} ${v[i].toInt()}',
].join('、');

/// [curve] 在 [ys] 上不减；返回最大的下降量（≤ 0 表示单调）
double _worstDrop(ToneCurve curve, List<double> ys) {
  var prev = curve.apply(ys.first);
  var worst = 0.0;
  for (final y in ys.skip(1)) {
    final out = curve.apply(y);
    worst = math.max(worst, prev - out);
    prev = out;
  }
  return worst;
}

void main() {
  // [0, 1.5] 上 4001 个点，暗部加密（按感知亮度等距）
  final ys = [
    for (var i = 0; i <= 4000; i++) decodePerceptual(encodePerceptual(1.5) * i / 4000),
  ];
  final highYs = [for (var i = 0; i <= 400; i++) 1.5 * math.pow(32 / 1.5, i / 400)];

  test('五个滑块的端点组合（−100 / 0 / 100，243 种）在 [0, 1.5] 和 [1.5, 32] 上都单调', () {
    for (final v in _combos(const [-100, 0, 100])) {
      final c = _curve(v);
      expect(_worstDrop(c, ys), lessThanOrEqualTo(0), reason: _label(v));
      expect(_worstDrop(c, highYs), lessThanOrEqualTo(0), reason: '${_label(v)}（曝光推高之后）');
    }
  });

  test('中间值的组合（−100 / −50 / 0 / 50 / 100，3125 种）单调', () {
    final coarse = [for (var i = 0; i < ys.length; i += 4) ys[i]];
    for (final v in _combos(const [-100, -50, 0, 50, 100])) {
      expect(_worstDrop(_curve(v), coarse), lessThanOrEqualTo(0), reason: _label(v));
    }
  });

  test('表本身严格递增（被黑色压到 0 的一段除外），纯黑仍是纯黑', () {
    for (final v in _combos(const [-100, 0, 100])) {
      final t = _curve(v).table;
      expect(t.first, 0, reason: _label(v));
      for (var i = 1; i < t.length; i++) {
        if (t[i - 1] > 0) expect(t[i], greaterThan(t[i - 1]), reason: '${_label(v)}：第 $i 点');
      }
    }
  });

  test('全为 0 时是恒等（shader 整段跳过），任何一个滑块不为 0 时不是', () {
    final id = ToneCurve.of();
    expect(id.isIdentity, isTrue);
    for (final y in [0.0, 0.01, 0.18, 1.0, 4.0]) {
      expect(id.apply(y), y);
    }
    for (var i = 0; i < 5; i++) {
      final v = [0.0, 0.0, 0.0, 0.0, 0.0]..[i] = 1;
      expect(_curve(v).isIdentity, isFalse, reason: _names[i]);
    }
  });

  // 128 个点、横轴 ln(1 + v/0.1)：单个滑块的误差 < 0.001；最大约 0.002（约半级），只在几个滑块同时
  // 拉到端点、曲率叠加的组合里，位置在最暗处（黑色提亮的起点）或白点附近
  test('查表与解析的 F 相差 ≤ 0.0025（感知亮度，约 0.6 级），v > 1.5 的直线外推是精确的', () {
    for (final v in _combos(const [-100, 0, 100])) {
      final c = _curve(v);
      final p = ToneParams(
        contrast: v[0] / 100,
        highlights: v[1] / 100,
        shadows: v[2] / 100,
        whites: v[3] / 100,
        blacks: v[4] / 100,
      );
      for (var i = 0; i <= 1000; i++) {
        final x = 1.5 * i / 1000;
        final limit = v.where((e) => e != 0).length <= 1 ? 0.001 : 0.0025;
        expect((c.lookup(x) - p.map(x)).abs(), lessThanOrEqualTo(limit), reason: '${_label(v)}：v = $x');
      }
      for (final x in [1.6, 2.0, 3.0, 4.4]) {
        expect((c.lookup(x) - p.map(x)).abs(), lessThanOrEqualTo(1e-5), reason: '${_label(v)}：v = $x');
      }
    }
  });

  group('方向与 Lightroom 一致（正 = 更亮 / 更强），作用在各自的影调段', () {
    double ev(List<double> v, double y) => math.log(_curve(v).apply(y) / y) / math.ln2;

    test('对比度：中灰不动，暗部变暗、亮部变亮（+）；反之（−）；−100 不会变成一块平灰', () {
      expect(ev([100, 0, 0, 0, 0], 0.18).abs(), lessThan(1e-3));
      expect(ev([100, 0, 0, 0, 0], 0.03), lessThan(-0.5));
      expect(ev([100, 0, 0, 0, 0], 0.5), greaterThan(0.2));
      expect(ev([-100, 0, 0, 0, 0], 0.03), greaterThan(0.5));
      expect(ev([-100, 0, 0, 0, 0], 0.5), lessThan(-0.2));
      final flat = _curve(const [-100, 0, 0, 0, 0]);
      expect(flat.apply(0.9) / flat.apply(0.02), greaterThan(10), reason: '−100 仍保留影调范围');
    });

    test('高光：只动亮部（−100 时 0.7 至少暗 0.5 EV，暗部不动），推过曝光的高光一起拉回', () {
      expect(ev([0, -100, 0, 0, 0], 0.7), lessThan(-0.5));
      expect(ev([0, 100, 0, 0, 0], 0.7), greaterThan(0.5));
      expect(ev([0, -100, 0, 0, 0], 0.02).abs(), lessThan(1e-3));
      expect(_curve(const [0, -100, 0, 0, 0]).apply(1.4), lessThan(1.0));
    });

    test('阴影：只动暗部（+100 时 0.03 至少亮 1 EV，亮部不动）', () {
      expect(ev([0, 0, 100, 0, 0], 0.03), greaterThan(1));
      expect(ev([0, 0, -100, 0, 0], 0.03), lessThan(-0.5));
      expect(ev([0, 0, 100, 0, 0], 0.7).abs(), lessThan(1e-3));
    });

    test('白色：只动最亮的一段', () {
      expect(ev([0, 0, 0, 100, 0], 0.8), greaterThan(0.3));
      expect(ev([0, 0, 0, -100, 0], 0.8), lessThan(-0.3));
      expect(ev([0, 0, 0, 100, 0], 0.18).abs(), lessThan(1e-3));
    });

    test('黑色：正 = 提亮最暗的一段（Lightroom 方向），负 = 压黑（最暗处钳到 0），中灰不动', () {
      expect(ev([0, 0, 0, 0, 100], 0.01), greaterThan(0.8));
      expect(_curve(const [0, 0, 0, 0, -100]).apply(0.002), 0);
      expect(ev([0, 0, 0, 0, -100], 0.02), lessThan(-0.3));
      expect(ev([0, 0, 0, 0, 100], 0.18).abs(), lessThan(1e-3));
      expect(ev([0, 0, 0, 0, -100], 0.18).abs(), lessThan(1e-3));
    });
  });

  group('宽照片的曲线（白以上还有内容，表到白的 16 倍）', () {
    ToneCurve wide(List<double> v) =>
        ToneCurve.of(contrast: v[0], highlights: v[1], shadows: v[2], whites: v[3], blacks: v[4], wide: true);
    final top = ToneCurve.wideTop;

    test('滑块的组合在 [0, 16] 和再推高的一段上都单调', () {
      final ys = [for (var i = 0; i <= 1500; i++) decodePerceptual(top * i / 1500)];
      final higher = [for (var i = 0; i <= 200; i++) 16 * math.pow(32, i / 200).toDouble()];
      for (final v in _combos(const [-100, -50, 0, 100])) {
        final c = wide(v);
        expect(_worstDrop(c, ys), lessThanOrEqualTo(0), reason: _label(v));
        expect(_worstDrop(c, higher), lessThanOrEqualTo(0), reason: '${_label(v)}（曝光推高之后）');
      }
    });

    test('高光 −100：白的 16 倍正好落到白，暗部不动', () {
      final c = wide(const [0, -100, 0, 0, 0]);
      expect(c.lookup(top), closeTo(1, 0.001));
      expect(c.apply(4), inInclusiveRange(0.6, 0.95));
      for (final v in [0.05, 0.2, 0.4]) {
        expect(c.lookup(v), closeTo(v, 0.001), reason: 'v = $v');
      }
    });

    test('不往回拉高光时，白以下与普通照片的同一条', () {
      for (final v in _combos(const [-100, 0, 100])) {
        if (v[1] < 0) continue;
        final a = wide(v), b = _curve(v);
        for (var x = 0.0; x <= 1; x += 0.01) {
          expect((a.lookup(x) - b.lookup(x)).abs(), lessThanOrEqualTo(0.004), reason: '${_label(v)}：v = $x');
        }
      }
    });

    test('查表与解析的 F 相差 ≤ 0.004（感知亮度，1 级），表外的直线外推是精确的', () {
      for (final v in _combos(const [-100, 0, 100])) {
        final c = wide(v);
        final p = ToneParams(
          contrast: v[0] / 100,
          highlights: v[1] / 100,
          shadows: v[2] / 100,
          whites: v[3] / 100,
          blacks: v[4] / 100,
          wide: true,
        );
        for (var i = 0; i <= 1000; i++) {
          final x = top * i / 1000;
          expect((c.lookup(x) - p.map(x)).abs(), lessThanOrEqualTo(0.004), reason: '${_label(v)}：v = $x');
        }
        if (v[1] >= 0) expect(c.lookup(6), closeTo(p.map(6), 1e-4), reason: _label(v));
      }
    });
  });
}
