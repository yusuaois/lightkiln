// 预览与导出一致（§3.1.6「预览与导出一致」②，阶段 4 验收）+ 导出降噪的能力回归（S9）
//
// ② 同 LOD 像素：同一文档、同一 LOD、整图，分别按 export 和 viewport 渲染；
//    8-bit 每个通道 |Δ| ≤ 1 的像素占比 ≥ 99.99%，且 max |Δ| ≤ 2（漏掉任何一个 pass 都远超这个阈值）。
//    再用真实的 Exporter.exportFullRes（标准图片路径，PNG 无损）对比全尺寸 viewport。
// S9：导出降噪只走 GPU 降噪节点（与预览同一个节点）：降噪确实生效，结果与预览一致。

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:e4pix/core/models/adjustment_params.dart';
import 'package:e4pix/render/export/exporter.dart';
import 'package:e4pix/render/graph/purpose_table.dart';
import 'package:e4pix/render/graph/shader_registry.dart';

import '../../helpers/render_helpers.dart';
import 'graph_fixtures.dart';

class _Px {
  final Uint8List rgba;
  final int w, h;
  _Px(this.rgba, this.w, this.h);
}

Future<_Px> _read(ui.Image img) async {
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  return _Px(bd!.buffer.asUint8List(), img.width, img.height);
}

/// (|Δ| ≤ 1 的像素占比, 最大 |Δ|)
(double, int) _compare(_Px a, _Px b) {
  expect((a.w, a.h), (b.w, b.h));
  var ok = 0, maxD = 0;
  final n = a.w * a.h;
  for (var i = 0; i < n; i++) {
    var d = 0;
    for (var c = 0; c < 4; c++) {
      d = math.max(d, (a.rgba[i * 4 + c] - b.rgba[i * 4 + c]).abs());
    }
    if (d <= 1) ok++;
    maxD = math.max(maxD, d);
  }
  return (ok / n, maxD);
}

void _expectConsistent(_Px a, _Px b, String reason) {
  final (ratio, maxD) = _compare(a, b);
  expect(ratio, greaterThanOrEqualTo(0.9999), reason: '$reason: 占比 $ratio');
  expect(maxD, lessThanOrEqualTo(2), reason: '$reason: max |Δ| = $maxD');
}

/// 横向相邻像素差的标准差（G 通道）：噪声量
double _noise(_Px a) {
  double s = 0;
  var n = 0;
  for (var y = 0; y < a.h; y++) {
    for (var x = 1; x < a.w; x++) {
      final d = a.rgba[(y * a.w + x) * 4 + 1] - a.rgba[(y * a.w + x - 1) * 4 + 1];
      s += d * d;
      n++;
    }
  }
  return math.sqrt(s / n);
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image source;
  late Directory tmp;
  late String input;
  final docs = graphDocuments();

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    tmp = Directory.systemTemp.createTempSync('e4pix_export_consistency_');
    input = p.join(tmp.path, 'src.png');
    final s = await makeSource();
    final png = await s.toByteData(format: ui.ImageByteFormat.png);
    s.dispose();
    File(input).writeAsBytesSync(png!.buffer.asUint8List());
    // 预览侧用同一个文件解码，输入与导出完全相同
    final codec = await ui.instantiateImageCodec(File(input).readAsBytesSync());
    source = (await codec.getNextFrame()).image;
  });

  tearDownAll(() {
    source.dispose();
    tmp.deleteSync(recursive: true);
  });

  Future<_Px> render(AdjustmentParams d, Purpose purpose, {int? w, int? h}) async {
    final r = await renderAt(
      shaders,
      source,
      d,
      width: w ?? source.width,
      height: h ?? source.height,
      purpose: purpose,
    );
    final px = await _read(r.image);
    r.dispose();
    return px;
  }

  Future<_Px> exportPng(AdjustmentParams d) async {
    final f = await Exporter.exportFullRes(
      inputPath: input,
      outputDir: tmp.path,
      filenameTemplate: 'out_${d.hashCode}',
      seq: 0,
      usedNames: {},
      format: ExportFormat.png,
      shaders: shaders,
      params: d,
      writeExif: false,
    );
    final codec = await ui.instantiateImageCodec(await f.readAsBytes());
    final img = (await codec.getNextFrame()).image;
    final px = await _read(img);
    img.dispose();
    return px;
  }

  group('同 LOD：export 与 viewport 用途', () {
    for (final e in docs.entries) {
      test(e.key, () async {
        for (final (w, h) in [(kSrcW, kSrcH), (96, 64)]) {
          final v = await render(e.value, Purpose.viewport, w: w, h: h);
          final x = await render(e.value, Purpose.export, w: w, h: h);
          _expectConsistent(x, v, '${e.key} @ ${w}x$h');
        }
      });
    }
  });

  group('真实导出（PNG）与全尺寸 viewport', () {
    for (final key in ['everything', 'denoise', 'brushes.multi', 'locals']) {
      test(key, () async {
        final v = await render(docs[key]!, Purpose.viewport);
        final x = await exportPng(docs[key]!);
        _expectConsistent(x, v, key);
      });
    }
  });

  group('S9：导出降噪只走 GPU 降噪节点', () {
    test('降噪确实生效，且与预览一致', () async {
      final off = await exportPng(AdjustmentParams.neutral);
      final on = await exportPng(docs['denoise']!);
      expect(_noise(on), lessThan(_noise(off) * 0.85));
      _expectConsistent(on, await render(docs['denoise']!, Purpose.viewport), 'denoise');
    });

    test('漏掉降噪会被一致性判据发现（反例）', () async {
      final with_ = await render(docs['denoise']!, Purpose.viewport);
      final without = await render(AdjustmentParams.neutral, Purpose.viewport);
      final (ratio, maxD) = _compare(with_, without);
      expect(ratio < 0.9999 || maxD > 2, isTrue);
    });
  });
}
