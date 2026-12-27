// Regression test of capabilities: the FragmentShader behavior that the geometry modules and
// contract tests depend on.
//
// assets/shaders/probe/shader_capability_probe.frag encodes platform behavior as colors, which are
// read back and compared. After a Flutter upgrade or a change of the rendering backend (Skia /
// Impeller), check here first:
//
// - flutter_tester can load and run a FragmentProgram, so contract tests can run as unit tests.
// - FlutterFragCoord() in a drawRect without transform returns the pixel center (i + 0.5, j + 0.5).
// - A loop with a constant bound can index a uniform array by its loop variable, and setFloat
//   indices agree with getUniformVec4Array.
// - One FragmentShader can set uniforms and draw several times in one Picture, each draw with the
//   values at that time.
// - Uniforms and samplers bound by name behave like those bound by index.
// - setImageSampler with each FilterQuality: the texel center for texture() is at (i + 0.5) / size,
//   none is nearest neighbor and low is bilinear. For mipmaps see below.
//
// Only printed, not checked: values of FlutterFragCoord under a canvas transform, and whether the
// backend is Impeller.
//
// Runs with `flutter test` on the host. On a device:
//   flutter run test/shader_capability_test.dart -d windows
//   flutter run test/shader_capability_test.dart -d <android device>

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

const _probeAsset = 'assets/shaders/probe/shader_capability_probe.frag';

// Uniform indices, in the order of declaration in the shader, not counting samplers.
const _iSize = 0;
const _iMode = 2;
const _iValue = 3;
const _iArr = 4;
const _iSample = 20;

void _log(String s) {
  // ignore: avoid_print
  print('[S1] $s');
}

Future<ui.Image> _imageFromRgba(Uint8List rgba, int w, int h) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

Future<Uint8List> _readRgba(ui.Image img) async {
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// Records a Picture and reads it back as RGBA.
Future<Uint8List> _record(int w, int h, void Function(ui.Canvas c) draw) async {
  final rec = ui.PictureRecorder();
  draw(ui.Canvas(rec));
  final pic = rec.endRecording();
  final img = await pic.toImage(w, h);
  pic.dispose();
  final px = await _readRgba(img);
  img.dispose();
  return px;
}

void main() {
  late ui.FragmentProgram program;
  late ui.Image dummy;

  setUpAll(() async {
    program = await ui.FragmentProgram.fromAsset(_probeAsset);
    dummy = await _imageFromRgba(Uint8List(4), 1, 1);
    _log(
      'platform=${Platform.operatingSystem} '
      'impeller=${ui.ImageFilter.isShaderFilterSupported}',
    );
  });

  tearDownAll(() => dummy.dispose());

  ui.FragmentShader shaderFor(int mode, int w, int h) {
    final s = program.fragmentShader();
    s.setFloat(_iSize, w.toDouble());
    s.setFloat(_iSize + 1, h.toDouble());
    s.setFloat(_iMode, mode.toDouble());
    s.setImageSampler(0, dummy);
    return s;
  }

  /// Modes 0 and 1 read back FlutterFragCoord of every pixel as (fract x, fract y, floor x, floor
  /// y).
  Future<List<(double, double, int, int)>> fragCoords(
    int w,
    int h,
    void Function(ui.Canvas c, ui.Paint p) draw,
  ) async {
    final s0 = shaderFor(0, w, h), s1 = shaderFor(1, w, h);
    final a = await _record(w, h, (c) => draw(c, ui.Paint()..shader = s0));
    final b = await _record(w, h, (c) => draw(c, ui.Paint()..shader = s1));
    s0.dispose();
    s1.dispose();
    return [
      for (int i = 0; i < w * h; i++)
        (a[i * 4] / 255, a[i * 4 + 1] / 255, a[i * 4 + 2], b[i * 4]),
    ];
  }

  test('flutter_tester and devices can load and run a FragmentProgram', () async {
    final s = shaderFor(3, 2, 2)..setFloat(_iValue, 1.0);
    final px = await _record(2, 2, (c) {
      c.drawRect(const ui.Rect.fromLTWH(0, 0, 2, 2), ui.Paint()..shader = s);
    });
    s.dispose();
    expect(px.sublist(0, 4), [255, 255, 255, 255]);
  });

  group('FlutterFragCoord', () {
    test('returns the pixel center (i + 0.5, j + 0.5) without a transform', () async {
      const w = 16, h = 8;
      final fc = await fragCoords(w, h, (c, p) {
        c.drawRect(const ui.Rect.fromLTWH(0, 0, w * 1.0, h * 1.0), p);
      });
      final bad = <String>[];
      for (int j = 0; j < h; j++) {
        for (int i = 0; i < w; i++) {
          final (fx, fy, ix, iy) = fc[j * w + i];
          if ((fx - 0.5).abs() > 0.01 ||
              (fy - 0.5).abs() > 0.01 ||
              ix != i ||
              iy != j) {
            bad.add('($i,$j) → (${ix + fx}, ${iy + fy})');
          }
        }
      }
      _log('fragCoord(0,0)=${fc[0]} fragCoord(15,7)=${fc[w * h - 1]}');
      expect(bad, isEmpty, reason: bad.take(8).join('\n'));
    });

    test('still the center of the pixel when drawRect does not start at the origin', () async {
      const w = 16, h = 8;
      final fc = await fragCoords(w, h, (c, p) {
        c.drawRect(const ui.Rect.fromLTWH(3, 2, 10, 5), p);
      });
      final (fx, fy, ix, iy) = fc[4 * w + 7];
      expect(ix + fx, closeTo(7.5, 0.01));
      expect(iy + fy, closeTo(4.5, 0.01));
    });

    test('values under a canvas transform (only recorded)', () async {
      const w = 8, h = 4;
      final translated = await fragCoords(w, h, (c, p) {
        c.translate(-100, -50);
        c.drawRect(const ui.Rect.fromLTWH(100, 50, w * 1.0, h * 1.0), p);
      });
      final scaled = await fragCoords(w, h, (c, p) {
        c.scale(2);
        c.drawRect(const ui.Rect.fromLTWH(0, 0, w / 2, h / 2), p);
      });
      String at(List<(double, double, int, int)> fc, int i, int j) {
        final (fx, fy, ix, iy) = fc[j * w + i];
        return '(${(ix + fx).toStringAsFixed(2)}, ${(iy + fy).toStringAsFixed(2)})';
      }

      _log(
        'translate(-100,-50): pixel (0,0) → ${at(translated, 0, 0)}, '
        '(5,3) → ${at(translated, 5, 3)}',
      );
      _log(
        'scale(2): pixel (0,0) → ${at(scaled, 0, 0)}, (5,3) → ${at(scaled, 5, 3)}',
      );
    });
  });

  group('uniform arrays', () {
    Future<List<List<int>>> renderArr(void Function(ui.FragmentShader) set) async {
      final s = shaderFor(2, 4, 1);
      set(s);
      final px = await _record(4, 1, (c) {
        c.drawRect(const ui.Rect.fromLTWH(0, 0, 4, 1), ui.Paint()..shader = s);
      });
      s.dispose();
      return [for (int i = 0; i < 4; i++) px.sublist(i * 4, i * 4 + 4)];
    }

    const want = [
      [51, 0, 0, 255],
      [0, 102, 0, 255],
      [0, 0, 153, 255],
      [204, 204, 204, 255],
    ];
    List<double> rgba(int k) => [for (final v in want[k]) v / 255];

    test('setFloat writes by index, and the loop variable reads it', () async {
      final got = await renderArr((s) {
        for (int k = 0; k < 4; k++) {
          for (int c = 0; c < 4; c++) {
            s.setFloat(_iArr + k * 4 + c, rgba(k)[c]);
          }
        }
      });
      expect(got, want);
    });

    test('getUniformVec4Array agrees with the setFloat indices', () async {
      final got = await renderArr((s) {
        final arr = s.getUniformVec4Array('uArr');
        for (int k = 0; k < 4; k++) {
          final v = rgba(k);
          arr[k].set(v[0], v[1], v[2], v[3]);
        }
      });
      expect(got, want);
    });
  });

  test('two draws of one shader in a Picture: each uses the uniforms at its draw', () async {
    final s = shaderFor(3, 4, 1);
    final paint = ui.Paint()..shader = s;
    final px = await _record(4, 1, (c) {
      s.setFloat(_iValue, 0.25);
      c.drawRect(const ui.Rect.fromLTWH(0, 0, 2, 1), paint);
      s.setFloat(_iValue, 0.75);
      c.drawRect(const ui.Rect.fromLTWH(2, 0, 2, 1), paint);
    });
    s.dispose();
    final left = px[0], right = px[8];
    _log('left half $left (set 0.25 → 64), right half $right (set 0.75 → 191)');
    expect((left - 64).abs() <= 1 && (right - 191).abs() <= 1, isTrue,
        reason: 'left $left right $right');
  });

  test('indices found by name follow the order of declaration', () {
    final s = program.fragmentShader();
    final got = {
      for (final n in ['uSize', 'uMode', 'uValue', 'uArr', 'uSample'])
        n: s.getUniformFloat(n, 0).shaderIndex,
    };
    s.dispose();
    _log('uniform indices: $got');
    expect(got, {
      'uSize': _iSize,
      'uMode': _iMode,
      'uValue': _iValue,
      'uArr': _iArr,
      'uSample': _iSample,
    });
  });

  test('binding by name gives the same result as binding by index', () async {
    final tex = await _imageFromRgba(
      Uint8List.fromList([10, 20, 30, 255, 200, 150, 100, 255]),
      2,
      1,
    );
    Future<Uint8List> run(bool byName) async {
      final s = program.fragmentShader();
      if (byName) {
        s.getUniformVec2('uSize').set(2, 1);
        s.getUniformFloat('uMode').set(4);
        s.getUniformVec4('uSample').set(0, 0, 2, 1);
        s.getImageSampler('uTex').set(tex);
      } else {
        // uSample.xy must be set to 0 explicitly. The uniform buffer is uninitialized memory
        // (SkData::MakeUninitialized in lib/ui/painting/fragment_shader.cc of the engine), although
        // the docs of setFloat promise a default of 0, so values of the previous shader can show
        // up.
        s.setFloat(_iSize, 2);
        s.setFloat(_iSize + 1, 1);
        s.setFloat(_iMode, 4);
        s.setFloat(_iSample, 0);
        s.setFloat(_iSample + 1, 0);
        s.setFloat(_iSample + 2, 2);
        s.setFloat(_iSample + 3, 1);
        s.setImageSampler(0, tex);
      }
      final px = await _record(2, 1, (c) {
        c.drawRect(const ui.Rect.fromLTWH(0, 0, 2, 1), ui.Paint()..shader = s);
      });
      s.dispose();
      return px;
    }

    final byIndex = await run(false);
    final byName = await run(true);
    tex.dispose();
    expect(byName, byIndex);
    expect(byIndex.sublist(0, 4), [10, 20, 30, 255]);
  });

  group('FilterQuality of setImageSampler', () {
    // 4×4 texture: R = 64·x, G = 64·y.
    Future<ui.Image> ramp() {
      final px = Uint8List(4 * 4 * 4);
      for (int y = 0; y < 4; y++) {
        for (int x = 0; x < 4; x++) {
          final o = (y * 4 + x) * 4;
          px[o] = 64 * x;
          px[o + 1] = 64 * y;
          px[o + 3] = 255;
        }
      }
      return _imageFromRgba(px, 4, 4);
    }

    Future<Uint8List> sample(
      ui.Image tex,
      ui.FilterQuality q,
      int outW,
      int outH,
      double off,
    ) async {
      final s = shaderFor(4, outW, outH);
      s.setFloat(_iSample, off);
      s.setFloat(_iSample + 1, off);
      s.setFloat(_iSample + 2, outW.toDouble());
      s.setFloat(_iSample + 3, outH.toDouble());
      s.setImageSampler(0, tex, filterQuality: q);
      final px = await _record(outW, outH, (c) {
        c.drawRect(
          ui.Rect.fromLTWH(0, 0, outW.toDouble(), outH.toDouble()),
          ui.Paint()..shader = s,
        );
      });
      s.dispose();
      return px;
    }

    test('texel centers are at (i + 0.5) / size: none, low and medium return exactly that texel', () async {
      final tex = await ramp();
      for (final q in ui.FilterQuality.values) {
        final px = await sample(tex, q, 4, 4, 0);
        final row = [for (int x = 0; x < 4; x++) px[(1 * 4 + x) * 4]];
        _log('$q offset 0: row 1 R = $row');
        // high is a bicubic filter that mixes in neighbors even at the texel center, so it is only
        // recorded.
        if (q != ui.FilterQuality.high) {
          expect(row, [0, 64, 128, 192], reason: '$q');
        }
      }
      tex.dispose();
    });

    test('offset of 0.25 texel: none takes the nearest texel, low interpolates bilinearly', () async {
      final tex = await ramp();
      final res = <ui.FilterQuality, List<int>>{};
      for (final q in ui.FilterQuality.values) {
        final px = await sample(tex, q, 4, 4, 0.25);
        res[q] = [for (int x = 0; x < 3; x++) px[(1 * 4 + x) * 4]];
        _log('$q offset 0.25: row 1 R = ${res[q]}');
      }
      tex.dispose();
      expect(res[ui.FilterQuality.none], [0, 64, 128]);
      expect(res[ui.FilterQuality.low], [16, 80, 144]);
    });

    test('sampling a 1 px checkerboard reduced by 16 (mipmap or not, only recorded)', () async {
      const n = 64;
      final px = Uint8List(n * n * 4);
      for (int y = 0; y < n; y++) {
        for (int x = 0; x < n; x++) {
          final o = (y * n + x) * 4;
          final v = (x + y).isEven ? 255 : 0;
          px[o] = px[o + 1] = px[o + 2] = v;
          px[o + 3] = 255;
        }
      }
      final tex = await _imageFromRgba(px, n, n);
      for (final q in ui.FilterQuality.values) {
        // The center of output pixel i maps to the center of texel 16i + 8.5, which is white, so it
        // reads 255 without mipmaps.
        final out = await sample(tex, q, 4, 4, 1 / 32);
        _log('$q reduced 16×: R = ${[for (int i = 0; i < 4; i++) out[i * 4]]}');
      }
      tex.dispose();
    });
  });
}
