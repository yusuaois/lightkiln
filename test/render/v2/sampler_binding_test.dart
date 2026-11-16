// 新管线的 sampler 绑定（NamedUniforms.sampler）：每个有多个 sampler 的 shader 读到的就是按名字绑给它
// 的那张图。flutter_tester 上永远成立；要在设备上跑才有意义：
//   flutter run test/render/v2/sampler_binding_test.dart -d <android 设备>
//
// 背景：dart:ui 的 getImageSampler(name) 在 Impeller（Vulkan）上给出的下标不是声明顺序，引擎却按声明
// 顺序绑定纹理。2304FPN6DC 上按名字绑定时，仿制 / 历史画笔读到的是覆盖率图（§3.5.12「k = 1 偏约 1 px」
// 的真正原因），蒙版组合的 uPrev / uComp 对调。一致性测试比的是同一设备上的两次渲染，两边错得一样，
// 发现不了；这里用「坐标图」直接看 shader 读的是哪张图、哪个纹素。

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/registry/local_params.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/develop_uniforms.dart';
import 'package:e4pix/render/graph/v2/named_uniforms.dart';
import 'package:e4pix/render/tone_curve.dart';
import 'package:e4pix/render/graph/v2/passes.dart';

import '../../helpers/render_helpers.dart';

const int _w = 300, _h = 200;

/// 每个像素的 R = x、G = y、B = 0x40（x、y < 256 时可逆）
Future<ui.Image> _coordImage() async {
  final px = Uint8List(_w * _h * 4);
  for (var y = 0; y < _h; y++) {
    for (var x = 0; x < _w; x++) {
      final o = (y * _w + x) * 4;
      px[o] = x & 255;
      px[o + 1] = y;
      px[o + 2] = 0x40;
      px[o + 3] = 255;
    }
  }
  final buf = await ui.ImmutableBuffer.fromUint8List(px);
  final desc = ui.ImageDescriptor.raw(buf, width: _w, height: _h, pixelFormat: ui.PixelFormat.rgba8888);
  final codec = await desc.instantiateCodec();
  try {
    return (await codec.getNextFrame()).image;
  } finally {
    codec.dispose();
    desc.dispose();
    buf.dispose();
  }
}

/// 整张同一个预乘白色覆盖率 [a]
Future<ui.Image> _solidCoverage(double a) => drawToImage(
  _w,
  _h,
  (c) => c.drawRect(
    const ui.Rect.fromLTWH(0, 0, _w * 1.0, _h * 1.0),
    ui.Paint()
      ..blendMode = ui.BlendMode.src
      ..color = ui.Color.fromRGBO(255, 255, 255, a),
  ),
);

Future<Uint8List> _draw(ui.Rect rect, NamedUniforms u) async {
  final img = await drawToImage(_w, _h, (c) => c.drawRect(rect, ui.Paint()..shader = u.shader));
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  img.dispose();
  return bd!.buffer.asUint8List();
}

List<int> _px(Uint8List px, int x, int y) => px.sublist((y * _w + x) * 4, (y * _w + x) * 4 + 4);

void main() {
  late ShaderRegistry shaders;
  late ui.Image coord, full, zero;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    coord = await _coordImage();
    full = await _solidCoverage(1);
    zero = await _solidCoverage(0);
  });

  tearDownAll(() {
    coord.dispose();
    full.dispose();
    zero.dispose();
  });

  // 一块不在原点的矩形（修饰工具都这样画）
  const rect = ui.Rect.fromLTWH(70, 40, 120, 90);
  const probes = [(80, 50), (150, 90), (189, 129)];

  test('history.frag：uSnapshot 读快照、uCoverage 读覆盖率（声明顺序与首次使用的顺序相反）', () async {
    final u = NamedUniforms.of(shaders, ShaderId.retouchHistory);
    u.vec4('uCovFrame', 0, 0, _w * 1.0, _h * 1.0);
    u.vec4('uInRect', 0, 0, _w * 1.0, _h * 1.0);
    u.float('uOpacity', 1);
    u.sampler('uSnapshot', coord);
    u.sampler('uCoverage', full);
    final px = await _draw(rect, u);
    for (final (x, y) in probes) {
      expect(_px(px, x, y), [x, y, 0x40, 255], reason: '($x, $y)');
    }
  });

  test('clone.frag：uInput 读段输入（带偏移）、uCoverage 读覆盖率', () async {
    final u = NamedUniforms.of(shaders, ShaderId.retouchClone);
    u.vec4('uOffset', 7, -5, 1, 0);
    u.vec4('uCovFrame', 0, 0, _w * 1.0, _h * 1.0);
    u.vec4('uSrcLimit', 0, 0, _w * 1.0, _h * 1.0);
    u.vec4('uInRect', 0, 0, _w * 1.0, _h * 1.0);
    u.vec4('uValidRect', 0, 0, _w * 1.0, _h * 1.0);
    u.sampler('uInput', coord);
    u.sampler('uCoverage', full);
    final px = await _draw(rect, u);
    for (final (x, y) in probes) {
      expect(_px(px, x, y), [x + 7, y - 5, 0x40, 255], reason: '($x, $y)');
    }
  });

  test('mask_compose.frag：uPrev、uComp 不对调（subtract：c = prev·(1 − x)）', () async {
    final prev = await _solidCoverage(0.25);
    final comp = await _solidCoverage(0.75);
    final u = NamedUniforms.of(shaders, ShaderId.maskCompose);
    u.vec4('uAnalyticA', 0, 0, 0, 0);
    u.vec4('uAnalyticB', 0, 0, 0, 0);
    u.vec4('uOutput', 0, 0, 1, 0);
    u.vec4('uOp', 1, 1, 1, 0);
    u.vec4('uFinal', 0, 1, 0, 0);
    u.vec2('uSize', _w * 1.0, _h * 1.0);
    u.sampler('uPrev', prev);
    u.sampler('uComp', comp);
    final px = await _draw(const ui.Rect.fromLTWH(0, 0, _w * 1.0, _h * 1.0), u);
    prev.dispose();
    comp.dispose();
    // 0.25·(1 − 0.75) = 0.0625（对调时是 0.75·(1 − 0.25) = 0.5625）
    for (final (x, y) in probes) {
      expect(_px(px, x, y)[3], closeTo(0.0625 * 255, 2), reason: '($x, $y)');
    }
  });

  test('local_apply.frag：uInput 读输入、uCoverage 读覆盖率', () async {
    final u = NamedUniforms.of(shaders, ShaderId.localApply);
    u.vec2('uSize', _w * 1.0, _h * 1.0);
    for (final d in localParamDefs) {
      if (d.uniformName case final n?) u.float(n, n == 'uExposure' ? 1.0 : d.neutral);
    }
    bindToneCurve(u, ToneCurve.identity);
    u.sampler('uInput', coord);
    u.sampler('uCoverage', zero);
    // 覆盖率为 0：输出 = 输入（对调时读到透明的覆盖率图当输入）
    final px = await _draw(const ui.Rect.fromLTWH(0, 0, _w * 1.0, _h * 1.0), u);
    for (final (x, y) in probes) {
      final p = _px(px, x, y);
      expect([p[0], p[1], p[2]], [x, y, 0x40], reason: '($x, $y)');
    }
  });

  test('heal.frag 模式 0：uInput 读段输入、uCoverage 读覆盖率（覆盖率 0 → 权重 1、颜色 = 输入）', () async {
    final u = NamedUniforms.of(shaders, ShaderId.retouchHeal);
    u.vec4('uOffset', 0, 0, 1, 0);
    u.vec4('uCovFrame', 0, 0, _w * 1.0, _h * 1.0);
    u.vec4('uSrcLimit', 0, 0, _w * 1.0, _h * 1.0);
    u.vec4('uInRect', 0, 0, _w * 1.0, _h * 1.0);
    u.vec4('uValidRect', 0, 0, _w * 1.0, _h * 1.0);
    u.vec2('uAux', 0, 0);
    u.sampler('uInput', coord);
    u.sampler('uCoverage', zero);
    u.sampler('uMembrane', full);
    u.sampler('uSourceMembrane', full);
    final px = await _draw(const ui.Rect.fromLTWH(0, 0, _w * 1.0, _h * 1.0), u);
    for (final (x, y) in probes) {
      expect(_px(px, x, y), [x, y, 0x40, 255], reason: '($x, $y)');
    }
  });
}
