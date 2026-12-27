// Sampler bindings (NamedUniforms.sampler): a shader with several samplers reads the image bound to
// each name. Always true on flutter_tester, so it only matters on devices:
//   flutter run test/render/v2/sampler_binding_test.dart -d <android device>
//
// The index from getImageSampler(name) in dart:ui is not the declaration order on Impeller
// (Vulkan), while the engine binds textures in declaration order. Binding by that index swaps
// textures on some devices, for example clone reads the coverage instead of its input. Consistency
// tests compare two renders on the same device, which are wrong in the same way, so this test uses
// a coordinate image that shows which image and which texel the shader reads.

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/registry/local_params.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/develop_uniforms.dart';
import 'package:lightkiln/render/graph/v2/mask_fold.dart';
import 'package:lightkiln/render/graph/v2/named_uniforms.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/render/tone_curve.dart';
import 'package:lightkiln/render/graph/v2/passes.dart';

import '../../helpers/render_helpers.dart';

const int _w = 300, _h = 200;

/// Each pixel has R = x, G = y, B = 0x40 (invertible for x, y < 256).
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

/// The same premultiplied white coverage [a] everywhere.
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

  // A rectangle away from the origin, as retouch tools draw.
  const rect = ui.Rect.fromLTWH(70, 40, 120, 90);
  const probes = [(80, 50), (150, 90), (189, 129)];

  test('history.frag: uSnapshot reads the snapshot, uCoverage the coverage (declared in the opposite order of first use)', () async {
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

  test('clone.frag: uInput reads the segment input (with offset), uCoverage the coverage', () async {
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

  // Mask fold: three coverage textures with different operations, c = 0 → add 0.25 → 0.25 →
  // subtract 0.5 → 0.125 → intersect 0.75 → 0.09375. Swapping 0 ↔ 1 gives 0.28 and 1 ↔ 2 gives
  // 0.031. Swapping 0 ↔ 2 also gives 0.094, so a fourth item tells those apart, see below.
  List<MaskFoldItem> threeTextures(ui.Image a, ui.Image b, ui.Image c) => [
    MaskFoldItem.texture(a),
    MaskFoldItem.texture(b, op: MaskOp.subtract),
    MaskFoldItem.texture(c, op: MaskOp.intersect, opacity: 0.5),
  ];
  // 0.25 → 0.25·(1 − 0.5) = 0.125 → 0.125·(1 − 0.5 + 0.5·0.75) = 0.109375
  const folded = 0.109375;

  test('mask_compose.frag: uCov0 / uCov1 / uCov2 are not swapped, uDeveloped reads the image after develop', () async {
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

    // The luminance range (highlights: smoothstep(0.25, 1, lum)) reads uDeveloped: white → 1. Any
    // other image (transparent or gray 0.25) gives 0.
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

  test('local_apply.frag: uInput reads the input, the three coverage textures and uDeveloped are not swapped', () async {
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
      // Dither off (rounding), because this checks which image each sampler reads.
      u.vec4('uDither', 0, 0, 0, 0);
      u.sampler('uInput', coord);
      u.debugExpectAll(shaderUniformNames[ShaderId.localApply]!);
      return u;
    }

    const all = ui.Rect.fromLTWH(0, 0, _w * 1.0, _h * 1.0);
    // Coverage 0: output = input. If uInput were swapped with a coverage it would read a
    // transparent image, and the other samplers have full coverage bound, so a wrong read would not
    // give 0.
    final px = await _draw(all, bind(items: [MaskFoldItem.texture(zero)], placeholder: full, developed: full));
    for (final (x, y) in probes) {
      final p = _px(px, x, y);
      expect([p[0], p[1], p[2]], [x, y, 0x40], reason: '($x, $y)');
    }

    // Three coverages: the strength of the effect is the result of the fold. From the output at
    // full coverage, out = in + (full − in)·c.
    final a = await _solidCoverage(0.25), b = await _solidCoverage(0.5), c = await _solidCoverage(0.75);
    final part = await _draw(all, bind(items: threeTextures(a, b, c), placeholder: zero));
    final whole = await _draw(all, bind(items: [MaskFoldItem.texture(full)], placeholder: zero));
    for (final (x, y) in probes) {
      final i = _px(px, x, y), p = _px(part, x, y), w = _px(whole, x, y);
      for (var ch = 0; ch < 2; ch++) {
        if ((w[ch] - i[ch]).abs() < 24) continue;
        expect((p[ch] - i[ch]) / (w[ch] - i[ch]), closeTo(folded, 0.05), reason: '($x, $y) channel $ch');
      }
    }

    // The luminance range reads uDeveloped (white → highlights curve = 1 → same as full coverage),
    // not uInput.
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

  test('heal.frag mode 0: uInput reads the segment input, uCoverage the coverage (coverage 0 → weight 1, color = input)', () async {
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
