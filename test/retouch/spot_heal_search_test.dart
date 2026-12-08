// 污点修复的自动选源（§3.5.16 决定 C；5c 手测 C4：长笔画的自动选源质量）：
// ① 斜的长笔画就近选源（紧挨着的平行位置）。以前要求源和目标的外包框不重叠，斜笔画的外包框很大，
//    只能选很远的地方（实测左塔尖那一笔选到 1050 px 外的天线和树梢）；
// ② 源连同它外一圈的内半圈（修复用外一圈求源的膜 M_S）不压在目标的笔画上：否则 S + M_T − M_S
//    会把瑕疵反着带进来（淡斑旁边是平的天空时最明显；渲染出来不能有鬼影）；
// ③ 源笔画内部的纹理比目标外一圈强得多时扣分：外一圈相似、内部却有一根枝条的位置不选；
// ④ 确定：同样的输入总选同一个偏移。
import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/retouch/retouch_runtime.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/retouch/spot_heal_search.dart';

import '../helpers/doc_v2_samples.dart';
import '../helpers/render_helpers.dart';

/// [w]×[h] 的 RGBA：[f] 给出灰度
Uint8List _gray(int w, int h, double Function(int x, int y) f) {
  final px = Uint8List(w * h * 4);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final v = f(x, y).round().clamp(0, 255);
      final o = (y * w + x) * 4;
      px[o] = v;
      px[o + 1] = v;
      px[o + 2] = v;
      px[o + 3] = 255;
    }
  }
  return px;
}

/// 确定性的细噪声（±a）
double _noise(int x, int y, double a) {
  final h = math.sin(x * 12.9898 + y * 78.233) * 43758.5453;
  return (h - h.floorToDouble() - 0.5) * 2 * a;
}

/// 点到折线的距离
double _dist(Vec2 p, List<Vec2> line) {
  if (line.length == 1) return (p - line.first).length;
  var best = double.infinity;
  for (var i = 0; i + 1 < line.length; i++) {
    final a = line[i], ab = line[i + 1] - a;
    final l2 = ab.dot(ab);
    final t = l2 == 0 ? 0.0 : ((p - a).dot(ab) / l2).clamp(0.0, 1.0);
    best = math.min(best, (p - (a + ab * t)).length);
  }
  return best;
}

/// 平移 [o] 后的折线与原折线的最近距离（逐点采样）
double _gap(List<Vec2> line, Vec2 o) {
  var best = double.infinity;
  for (var i = 0; i + 1 < line.length; i++) {
    for (var k = 0; k <= 20; k++) {
      final p = line[i] + (line[i + 1] - line[i]) * (k / 20);
      best = math.min(best, _dist(p + o, line));
    }
  }
  if (line.length == 1) best = o.length;
  return best;
}

void main() {
  const w = 600, h = 600;
  final frame = RasterFrame.covering(w.toDouble(), h.toDouble(), w, h);

  test('① 斜的长笔画就近选源；② 源连同外一圈不压在目标笔画上', () {
    // 平缓的渐变 + 均匀的细噪声：哪里的统计都一样，最好的源就是近处的
    final rgba = _gray(w, h, (x, y) => 120 + 0.05 * y + _noise(x, y, 6));
    final line = const [Vec2(120, 120), Vec2(480, 480)];
    final s = strokeOf('s', line, radius: 12, hardness: 0.6);
    final o = searchSpotHealOffset(rgba: rgba, frame: frame, stroke: s)!;
    // 以前外包框不能重叠：|dx| 或 |dy| ≥ 外包框（约 390 px）
    expect(o.length, lessThan(8 * s.radius), reason: '偏移 $o');
    expect(_gap(line, o), greaterThanOrEqualTo(2 * s.radius + 0.5 * healHalo(s) - 2), reason: '偏移 $o');
  });

  test('② 淡斑旁边是平的天空：源（含外一圈）不压在淡斑上', () {
    const spot = Vec2(300, 300);
    final rgba = _gray(w, h, (x, y) {
      final d = (Vec2(x.toDouble(), y.toDouble()) - spot).length;
      return 170 + 0.03 * x + _noise(x, y, 1.5) - (d < 6 ? 8 : 0);
    });
    final s = strokeOf('s', const [spot], radius: 10, hardness: 0.6);
    final o = searchSpotHealOffset(rgba: rgba, frame: frame, stroke: s)!;
    expect(o.length, greaterThanOrEqualTo(2 * s.radius + 0.5 * healHalo(s) - 2), reason: '偏移 $o');
  });

  test('② 淡斑旁边是平的天空：渲染出来没有反着的鬼影', () async {
    // 天空：平缓的渐变；淡斑：比周围暗 10，半径 7；污点修复一笔点在淡斑上（半径 12）
    const sw = 320, sh = 240;
    const spot = Vec2(160, 120);
    double sky(int x, int y) => 150 + 0.1 * x + 0.05 * y;
    final rgba = _gray(sw, sh, (x, y) {
      final d = (Vec2(x + 0.5, y + 0.5) - spot).length;
      return sky(x, y) - (d < 7 ? 10 : 0);
    });
    final done = Completer<ui.Image>();
    ui.decodeImageFromPixels(rgba, sw, sh, ui.PixelFormat.rgba8888, done.complete);
    final image = await done.future;
    addTearDown(image.dispose);
    final src = sourceOf(sw, sh);
    final doc = EditDocument(
      source: src,
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_main'),
            strokes: [
              RetouchStroke(
                stroke: strokeOf('s_spot', const [spot], radius: 12, hardness: 0.6),
                toolId: 'spotHeal',
                toolVersion: 1,
                data: SpotHealData.pending,
              ),
            ],
          ),
        ],
      ),
    );
    final shaders = await loadShaderRegistry();
    // 没有源点的一笔在渲染里是跳过的（阶段 7c）：先搜出源点（界面上由 SpotHealResolver 做、写回文档）
    final res = await DocRenderExecutor(shaders).resolvePendingSpotHeals(doc, CanonicalSource(image, src));
    expect(res.notFound, isEmpty);
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: res.document,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(image, src),
        outputLod: 0,
      ),
    );
    final bd = await r.image.toByteData(format: ui.ImageByteFormat.rawRgba);
    r.dispose();
    final px = bd!.buffer.asUint8List();
    var worst = 0.0;
    for (var y = 100; y < 140; y++) {
      for (var x = 140; x < 180; x++) {
        worst = math.max(worst, (px[(y * sw + x) * 4] - sky(x, y)).abs());
      }
    }
    // 淡斑去掉了（原来差 10），也没有反着变亮的鬼影
    expect(worst, lessThanOrEqualTo(3), reason: '修复区域离天空最多差 $worst');
  });

  test('③ 外一圈相似、内部有一根枝条的位置不选', () {
    // 到处是粗糙的纹理，只有目标右边一条水平的平滑带（像一条天空）；带里离目标最近的位置有一根
    // 比笔画还短的暗枝条：在那里取源时外一圈是平滑的（和目标外一圈相似），内部却有枝条
    const at = Vec2(300, 300);
    const r = 12.0;
    final branchX = at.x + 36;
    final rgba = _gray(w, h, (x, y) {
      final smooth = x >= 270 && (y - at.y).abs() <= 30;
      final inBranch = (x - branchX).abs() < 2 && (y - at.y).abs() < r * 0.8;
      return 180 + _noise(x, y, smooth ? 1 : 10) - (inBranch ? 90 : 0);
    });
    final s = strokeOf('s', const [at], radius: r, hardness: 0.6);
    final o = searchSpotHealOffset(rgba: rgba, frame: frame, stroke: s)!;
    // 源笔画核心（半径 r）里不能有枝条
    final src = at + o;
    final hits = (src.x - branchX).abs() < r + 2 && (src.y - at.y).abs() < r + r * 0.8;
    expect(hits, isFalse, reason: '源 $src 压在枝条上');
  });

  test('④ 确定：同样的输入总选同一个偏移', () {
    final rgba = _gray(w, h, (x, y) => 100 + 40 * math.sin(x / 9) * math.cos(y / 13) + _noise(x, y, 4));
    final s = strokeOf('s', const [Vec2(200, 250), Vec2(260, 330), Vec2(330, 360)], radius: 14, hardness: 0.6);
    final a = searchSpotHealOffset(rgba: rgba, frame: frame, stroke: s);
    final b = searchSpotHealOffset(rgba: Uint8List.fromList(rgba), frame: frame, stroke: s);
    expect(a, isNotNull);
    expect(a, b);
  });
}
