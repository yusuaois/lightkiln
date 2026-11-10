// 修复的颜色模型（§3.5.13 第 1 条 → §3.5.16：PS 式 + 限制色度偏移）：
//   out = M_T + D′，D = S − M_S（源相对它自己外一圈的膜的偏差），D′ = 亮度(D) + 限幅(色度(D), k)
// 也就是「源的纹理 + 边界颜色匹配」（PS 修复画笔 / 泊松融合），源的色度偏差限制在 k = 0.03 以内，
// 跨过另一种颜色的物体时不把大块的颜色带进来。
// ① 彩色纹理带过来：源是细的红 / 绿相间纹理（色度幅度在 k 以内），目标是平的灰绿；修复后笔画内部
//    也有同样幅度的红 / 绿相间（以前只带亮度细节，颜色被压平）；
// ② 色度偏移有上限：源里有一大块鲜红，修复后内部相对目标颜色的色度偏移不超过 k，亮度差照样带过来；
// ③ 笔画边缘无缝：外一圈不变，靠近边缘处与目标的差很小。
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/retouch/heal_tool.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int kW = 384, kH = 256;
const _target = [110, 130, 100];

/// 左半边平的灰绿（目标）；右半边：[source] 给出每个像素的颜色
Future<ui.Image> _image(List<int> Function(int x, int y) source) {
  final px = Uint8List(kW * kH * 4);
  for (var y = 0; y < kH; y++) {
    for (var x = 0; x < kW; x++) {
      final c = x < kW ~/ 2 ? _target : source(x, y);
      final o = (y * kW + x) * 4;
      for (var k = 0; k < 3; k++) {
        px[o + k] = c[k].clamp(0, 255);
      }
      px[o + 3] = 255;
    }
  }
  final done = Completer<ui.Image>();
  ui.decodeImageFromPixels(px, kW, kH, ui.PixelFormat.rgba8888, done.complete);
  return done.future;
}

double _lum(num r, num g, num b) => 0.2126 * r + 0.7152 * g + 0.0722 * b;

void main() {
  late ShaderRegistry shaders;
  setUpAll(() async {
    shaders = await loadShaderRegistry();
  });

  /// 左半边中间画一笔横的修复，源取在右半边（偏移 +192）
  Future<Uint8List> heal(ui.Image image) async {
    final src = sourceOf(kW, kH);
    final doc = EditDocument(
      source: src,
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_main'),
            strokes: [
              RetouchStroke(
                stroke: strokeOf('s_h', const [Vec2(40, 128), Vec2(150, 128)], radius: 30, hardness: 0.7),
                toolId: 'heal',
                toolVersion: 1,
                data: const OffsetToolData(Vec2(192, 0)),
              ),
            ],
          ),
        ],
      ),
    );
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: CanonicalSource(image, src), outputLod: 0),
    );
    final bd = await r.image.toByteData(format: ui.ImageByteFormat.rawRgba);
    r.dispose();
    return bd!.buffer.asUint8List();
  }

  /// 笔画核心（中线 ±12 px，两端各留 20 px）
  Iterable<int> core() sync* {
    for (var y = 116; y <= 140; y++) {
      for (var x = 60; x <= 130; x++) {
        yield (y * kW + x) * 4;
      }
    }
  }

  test('① 彩色纹理带过来（以前只带亮度，颜色被压平）', () async {
    // 红 / 绿交替的竖条纹，亮度相同、色度幅度 ±5（在 k = 0.03 ≈ 7.6 / 255 以内）
    final image = await _image((x, y) => x.isEven ? [125, 117, 112] : [115, 122, 113]);
    addTearDown(image.dispose);
    final px = await heal(image);
    var sum = 0.0, n = 0;
    for (final i in core()) {
      final rg = px[i] - px[i + 1];
      final rgNext = px[i + 4] - px[i + 5];
      sum += (rg - rgNext).abs();
      n++;
    }
    // 源里相邻两列的 R − G 差 = |8 − (−7)| = 15
    expect(sum / n, greaterThan(10), reason: '相邻两列 R − G 的平均差 ${sum / n}');
  });

  test('② 色度偏移不超过 k，亮度差照样带过来', () async {
    // 右半边灰绿，中间一大块鲜红（源窗口里）
    final image = await _image(
      (x, y) => (x - 192 - 95).abs() < 30 && (y - 128).abs() < 18 ? [220, 40, 40] : _target,
    );
    addTearDown(image.dispose);
    final px = await heal(image);
    final tl = _lum(_target[0], _target[1], _target[2]);
    final tc = [for (final v in _target) v - tl];
    var worstChroma = 0.0, lumShift = 0.0;
    for (var y = 120; y <= 136; y++) {
      for (var x = 85; x <= 105; x++) {
        final i = (y * kW + x) * 4;
        final l = _lum(px[i], px[i + 1], px[i + 2]);
        final dc = math.sqrt([
          for (var k = 0; k < 3; k++) math.pow(px[i + k] - l - tc[k], 2),
        ].reduce((a, b) => a + b));
        worstChroma = math.max(worstChroma, dc);
        lumShift = math.max(lumShift, (l - tl).abs());
      }
    }
    expect(worstChroma, lessThanOrEqualTo(kHealChromaLimit * 255 + 3), reason: '色度偏移 $worstChroma');
    // 红块比灰绿暗约 48：亮度差（源的纹理）要带过来
    expect(lumShift, greaterThan(25), reason: '亮度差 $lumShift');
  });

  test('③ 笔画边缘无缝：外一圈不变，靠近边缘处与目标很接近', () async {
    final image = await _image((x, y) => [(150 + 40 * math.sin(x / 7)).round(), 90, (60 + 30 * math.cos(y / 5)).round()]);
    addTearDown(image.dispose);
    final px = await heal(image);
    var outside = 0, nearEdge = 0.0, n = 0;
    for (var x = 60; x <= 130; x++) {
      for (final y in [128 - 34, 128 + 34]) {
        final i = (y * kW + x) * 4;
        for (var k = 0; k < 3; k++) {
          outside = math.max(outside, (px[i + k] - _target[k]).abs());
        }
      }
      for (final y in [128 - 27, 128 + 27]) {
        final i = (y * kW + x) * 4;
        for (var k = 0; k < 3; k++) {
          nearEdge += (px[i + k] - _target[k]).abs();
          n++;
        }
      }
    }
    expect(outside, lessThanOrEqualTo(1), reason: '笔画外');
    expect(nearEdge / n, lessThan(6), reason: '边缘附近与目标的平均差');
  });
}
