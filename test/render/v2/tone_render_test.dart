// 影调曲线在 shader 里的结果 = Dart 的 ToneCurve（全局 develop.frag、局部 local_apply.frag）
//
// 灰阶渐变过一遍渲染图，逐像素与 Dart 参照比：P⁻¹(F(P(Y))) 再编码。曲线按比例作用于线性 RGB，
// 所以彩色像素的通道比例（色相）不变。这组测试也在设备套件的 develop 组里跑：表放在 uniform 数组里、
// 用循环和帽子权重插值，Impeller / Vulkan 上的数组布局和循环要在真机上确认。

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/tone_curve.dart';

import '../../helpers/image_metrics.dart';
import '../../helpers/m2_helpers.dart';
import '../../helpers/render_helpers.dart';

const _w = 256, _h = 2;

/// 第 0 行灰阶 0..255；第 1 行一种中等饱和的橙色，亮度随 x 变化
Uint8List _pixels() {
  final px = Uint8List(_w * _h * 4);
  for (var x = 0; x < _w; x++) {
    final i = x * 4;
    px[i] = x;
    px[i + 1] = x;
    px[i + 2] = x;
    px[i + 3] = 255;
    final j = (_w + x) * 4;
    px[j] = x;
    px[j + 1] = (x * 0.6).round();
    px[j + 2] = (x * 0.3).round();
    px[j + 3] = 255;
  }
  return px;
}

double _dec(int v) => decodePerceptual(v / 255);

void main() {
  late ShaderRegistry shaders;
  late ui.Image source;
  const info = SourceInfo(_w, _h);

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    final done = Completer<ui.Image>();
    ui.decodeImageFromPixels(_pixels(), _w, _h, ui.PixelFormat.rgba8888, done.complete);
    source = await done.future;
  });

  tearDownAll(() => source.dispose());

  Future<Rgba8> render(EditDocument doc) async {
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: doc,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(source, info),
        outputLod: 0,
      ),
    );
    final out = await readback(r.image);
    r.dispose();
    return out;
  }

  /// 覆盖整幅的局部调整
  LocalAdjustment wholeImage(Map<String, double> params) => LocalAdjustment(
    id: const NodeId('l_all'),
    effect: ParamsEffect(LocalParamValues(params)),
    components: [
      BrushComponent(
        id: const NodeId('c_all'),
        strokes: [
          Stroke(
            id: const NodeId('s_all'),
            radius: 1e5,
            hardness: 1,
            points: StrokePoints.fromVecs(const [Vec2(_w / 2, _h / 2)]),
          ),
        ],
      ),
    ],
  );

  const settings = <String, List<double>>{
    '对比度 +100': [100, 0, 0, 0, 0],
    '对比度 −100': [-100, 0, 0, 0, 0],
    '高光 −100 + 白色 −100': [0, -100, 0, -100, 0],
    '阴影 +100 + 黑色 +100': [0, 0, 100, 0, 100],
    '黑色 −100': [0, 0, 0, 0, -100],
    '五项都拉满': [100, 100, 100, 100, 100],
    '常用组合': [25, -40, 35, 10, 15],
  };

  for (final local in [false, true]) {
    final where = local ? '局部' : '全局';
    for (final e in settings.entries) {
      test('$where ${e.key}：灰阶与 Dart 参照逐像素差 ≤ 1 级；彩色像素的通道比例不变', () async {
        final v = e.value;
        final curve = ToneCurve.of(contrast: v[0], highlights: v[1], shadows: v[2], whites: v[3], blacks: v[4]);
        final keys = ['contrast', 'highlights', 'shadows', 'whites', 'blacks'];
        final doc = local
            ? EditDocument(source: info, locals: [wholeImage({for (var i = 0; i < 5; i++) keys[i]: v[i]})])
            : EditDocument(
                source: info,
                develop: DevelopParams(
                  contrast: v[0],
                  highlights: v[1],
                  shadows: v[2],
                  whites: v[3],
                  blacks: v[4],
                ),
              );
        final out = await render(doc);
        var worst = 0.0;
        for (var x = 0; x < _w; x++) {
          final y = _dec(x);
          final want = encodePerceptual(curve.apply(y).clamp(0.0, 1.0)) * 255;
          worst = math.max(worst, (out.at(x, 0, 1) - want).abs());
        }
        expect(worst, lessThanOrEqualTo(1.0), reason: '灰阶最多差 $worst 级');

        // 彩色：线性光里 R : G : B 不变（三个通道都没被钳、也不太暗时比）
        var checked = 0;
        for (var x = 64; x < _w; x++) {
          final r = out.at(x, 1, 0), g = out.at(x, 1, 1), b = out.at(x, 1, 2);
          if (r >= 250 || b < 40) continue;
          final ratioIn = _dec((x * 0.6).round()) / _dec(x);
          final ratioOut = _dec(g) / _dec(r);
          expect((ratioOut - ratioIn).abs(), lessThanOrEqualTo(0.03), reason: 'x = $x：G/R $ratioIn → $ratioOut');
          checked++;
        }
        if (v.every((s) => s <= 0)) expect(checked, greaterThan(20));
      });
    }
  }

  test('五个滑块全为 0：全局、局部都逐位等于中性渲染（影调段整段跳过）', () async {
    final neutral = await render(const EditDocument(source: info));
    final zeroLocal = await render(EditDocument(source: info, locals: [wholeImage(const {'contrast': 0})]));
    expect(maxDelta(zeroLocal, neutral).every((d) => d == 0), isTrue);
  });
}
