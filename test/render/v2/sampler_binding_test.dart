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

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/registry/local_params.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/develop_uniforms.dart';
import 'package:e4pix/render/graph/v2/mask_fold.dart';
import 'package:e4pix/render/graph/v2/named_uniforms.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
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

  // 蒙版的折叠（6i）：三张覆盖率纹理按运算各不相同，任何两张对调结果都不同
  //   c = 0 → 加 0.25 → 0.25 → 减 0.5 → 0.125 → 交 0.75 → 0.09375
  //   （0 ↔ 1 对调：0.28；1 ↔ 2 对调：0.031；0 ↔ 2 对调：0.094·… = 0.375·0.25 = 0.094 → 用第四项区分：见下）
  List<MaskFoldItem> threeTextures(ui.Image a, ui.Image b, ui.Image c) => [
    MaskFoldItem.texture(a),
    MaskFoldItem.texture(b, op: MaskOp.subtract),
    MaskFoldItem.texture(c, op: MaskOp.intersect, opacity: 0.5),
  ];
  // 0.25 → 0.25·(1 − 0.5) = 0.125 → 0.125·(1 − 0.5 + 0.5·0.75) = 0.109375
  const folded = 0.109375;

  test('mask_compose.frag：uCov0 / uCov1 / uCov2 不对调，uDeveloped 读调色之后的图', () async {
    final a = await _solidCoverage(0.25), b = await _solidCoverage(0.5), c = await _solidCoverage(0.75);
    const all = ui.Rect.fromLTWH(0, 0, _w * 1.0, _h * 1.0);
    final u = NamedUniforms.of(shaders, ShaderId.maskCompose);
    bindMaskFold(
      u,
      items: threeTextures(a, b, c),
      rect: const TileRect(0, 0, _w, _h),
      lodScale: 1,
      amount: 1,
      invert: false,
      placeholder: zero,
    );
    u.vec2('uSize', _w * 1.0, _h * 1.0);
    u.debugExpectAll(shaderUniformNames[ShaderId.maskCompose]!);
    final px = await _draw(all, u);
    for (final (x, y) in probes) {
      expect(_px(px, x, y)[3], closeTo(folded * 255, 1.5), reason: '($x, $y)');
    }

    // 明亮度范围（高光：smoothstep(0.25, 1, lum)）读 uDeveloped：白色 → 1；读成别的图（透明 / 0.25 的灰）→ 0
    final u2 = NamedUniforms.of(shaders, ShaderId.maskCompose);
    bindMaskFold(
      u2,
      items: [
        MaskFoldItem.range(const LuminanceRangeComponent(id: NodeId('c'), op: MaskOp.add, curve: LumPresetCurve(LumPreset.highlights))),
      ],
      rect: const TileRect(0, 0, _w, _h),
      lodScale: 1,
      amount: 1,
      invert: false,
      placeholder: a,
      developed: full,
    );
    u2.vec2('uSize', _w * 1.0, _h * 1.0);
    final px2 = await _draw(all, u2);
    for (final (x, y) in probes) {
      expect(_px(px2, x, y)[3], 255, reason: '($x, $y)');
    }
    for (final i in [a, b, c]) {
      i.dispose();
    }
  });

  test('local_apply.frag：uInput 读输入，覆盖率的三张纹理和 uDeveloped 不对调', () async {
    NamedUniforms bind({required List<MaskFoldItem> items, required ui.Image placeholder, ui.Image? developed}) {
      final u = NamedUniforms.of(shaders, ShaderId.localApply);
      u.vec2('uSize', _w * 1.0, _h * 1.0);
      for (final d in localParamDefs) {
        if (d.uniformName case final n?) u.float(n, n == 'uExposure' ? 1.0 : d.neutral);
      }
      bindToneCurve(u, ToneCurve.identity);
      bindMaskFold(
        u,
        items: items,
        rect: const TileRect(0, 0, _w, _h),
        lodScale: 1,
        amount: 1,
        invert: false,
        placeholder: placeholder,
        developed: developed,
      );
      // 量化的抖动关着（四舍五入）：这里查的是 sampler 读的是哪张图
      u.vec4('uDither', 0, 0, 0, 0);
      u.sampler('uInput', coord);
      u.debugExpectAll(shaderUniformNames[ShaderId.localApply]!);
      return u;
    }

    const all = ui.Rect.fromLTWH(0, 0, _w * 1.0, _h * 1.0);
    // 覆盖率为 0：输出 = 输入（uInput 与覆盖率对调时读到透明的图当输入；别的 sampler 绑满的覆盖率，读错了就不是 0）
    final px = await _draw(all, bind(items: [MaskFoldItem.texture(zero)], placeholder: full, developed: full));
    for (final (x, y) in probes) {
      final p = _px(px, x, y);
      expect([p[0], p[1], p[2]], [x, y, 0x40], reason: '($x, $y)');
    }

    // 三张覆盖率：效果的强度 = 折叠的结果。从「满覆盖率的输出」反推：out = in + (full − in)·c
    final a = await _solidCoverage(0.25), b = await _solidCoverage(0.5), c = await _solidCoverage(0.75);
    final part = await _draw(all, bind(items: threeTextures(a, b, c), placeholder: zero));
    final whole = await _draw(all, bind(items: [MaskFoldItem.texture(full)], placeholder: zero));
    for (final (x, y) in probes) {
      final i = _px(px, x, y), p = _px(part, x, y), w = _px(whole, x, y);
      for (var ch = 0; ch < 2; ch++) {
        if ((w[ch] - i[ch]).abs() < 24) continue;
        expect((p[ch] - i[ch]) / (w[ch] - i[ch]), closeTo(folded, 0.05), reason: '($x, $y) 通道 $ch');
      }
    }

    // 明亮度范围读 uDeveloped（白色 → 高光曲线 = 1 → 与满覆盖率相同），不是 uInput
    final ranged = await _draw(
      all,
      bind(
        items: [
          MaskFoldItem.range(const LuminanceRangeComponent(id: NodeId('c'), op: MaskOp.add, curve: LumPresetCurve(LumPreset.highlights))),
        ],
        placeholder: zero,
        developed: full,
      ),
    );
    for (final (x, y) in probes) {
      expect(_px(ranged, x, y), _px(whole, x, y), reason: '($x, $y)');
    }
    for (final i in [a, b, c]) {
      i.dispose();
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
