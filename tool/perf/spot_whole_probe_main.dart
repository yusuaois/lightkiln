// 污点修复搜索的渲染那一段：整层那条路与按区域（`DocRenderExecutor.debugSpotWholeLayer` = true / false）在同一个
// 进程里对照（profile 包）。
//
// - 文档：§3.2.10 的合成文档迁移成 v2——没有别的修饰、已有 100 笔仿制、500 局部 + 100 仿制（搜索只看修饰层，局部调整
//   不进搜索的文档）；
// - 源图：6048×4024，手里是金字塔的第 2 层（1512×1006，像照片的合成纹理），与 app 里打开 24 MP RAW 之后相同的那一层；
// - 笔（适应窗口，笔刷是污点修复的默认 0.015 × 输出宽度 = 90.7 C px）：脚本的那一笔（横向 0.15、30 个点）、中等的
//   一笔（横向 0.05）、点一下；另有几笔半径不同的点（frame 不同，那一块盖住 frame 的不同比例：看「只覆盖大半时要不要
//   也走整层」）。
// 每一种两条路交替各 [_reps] 次，每次一个新的缓存（冷），只有源图那一层先放进去（同一 frame 的第二笔起 app 里就是这样；
// 第一笔要多算那一层，两条路相同）。另有一次带缓存再搜（同一个缓存）。
// 打印 `SPOTWHOLE {json}` 一行一条，最后 `SPOTWHOLE DONE`。
// 用法：fvm flutter run --profile -d <设备> tool/perf/spot_whole_probe_main.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/persistence/migrations/v1_to_v2.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/retouch/spot_heal_search.dart';

import 'synthetic_doc.dart';

const _sw = 6048, _sh = 4024;
const _reps = 5;

void _log(Map<String, Object?> m) => debugPrint('SPOTWHOLE ${jsonEncode(m)}');

/// 像照片的合成纹理（渐变 + 三层值噪声 + 每像素噪声）
Uint8List _texture(int w, int h, int seed) {
  final rnd = math.Random(seed);
  final px = Uint8List(w * h * 4);
  final cells = [24, 12, 6];
  final lats = [
    for (final c in cells)
      Float64List.fromList([for (var i = 0; i < (w ~/ c + 2) * (h ~/ c + 2); i++) rnd.nextDouble() - 0.5]),
  ];
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      var v = 60 + 120.0 * x / w;
      for (var o = 0; o < cells.length; o++) {
        final c = cells[o], gw = w ~/ c + 2;
        final fx = x / c, fy = y / c;
        final ix = fx.floor(), iy = fy.floor();
        final tx = fx - ix, ty = fy - iy;
        final l = lats[o];
        final a = l[iy * gw + ix], b = l[iy * gw + ix + 1], cc = l[(iy + 1) * gw + ix], d = l[(iy + 1) * gw + ix + 1];
        v += (60.0 / (o + 1)) * ((a * (1 - tx) + b * tx) * (1 - ty) + (cc * (1 - tx) + d * tx) * ty);
      }
      v += rnd.nextDouble() * 6 - 3;
      final o = (y * w + x) * 4;
      px[o] = v.clamp(0, 255).toInt();
      px[o + 1] = (v * 0.92).clamp(0, 255).toInt();
      px[o + 2] = (v * 0.75).clamp(0, 255).toInt();
      px[o + 3] = 255;
    }
  }
  return px;
}

Future<ui.Image> _image(Uint8List px, int w, int h) async {
  final buf = await ui.ImmutableBuffer.fromUint8List(px);
  final desc = ui.ImageDescriptor.raw(buf, width: w, height: h, pixelFormat: ui.PixelFormat.rgba8888);
  final codec = await desc.instantiateCodec();
  final frame = await codec.getNextFrame();
  codec.dispose();
  desc.dispose();
  buf.dispose();
  return frame.image;
}

EditDocument _docOf(int locals, int clones) {
  final v1 = syntheticDocument(strokes: locals, srcW: _sw, srcH: _sh, cloneStrokes: clones);
  return V1ToV2.toModel({'version': 1, 'params': v1.toJson()}, const SourceInfo(_sw, _sh), const {}).document;
}

/// 文档最后加上这一笔污点修复（没有源点）：最后一个修饰层，没有时新建
EditDocument _withSpot(EditDocument d, RetouchStroke s) =>
    d.appendRetouchStroke(s, newLayerId: const NodeId('spot_layer'));

RetouchStroke _spot(double cx, double cy, double span, double r, int n) => RetouchStroke(
  stroke: Stroke(
    id: const NodeId('spot'),
    mode: StrokeMode.paint,
    radius: r,
    hardness: 0.6,
    flow: 1,
    opacity: 1,
    points: StrokePoints.fromVecs([
      for (var i = 0; i < n; i++)
        Vec2(cx - span / 2 + (n == 1 ? span / 2 : span * i / (n - 1)), cy + (n == 1 ? 0 : 6 * math.sin(i / 3))),
    ]),
  ),
  toolId: 'spotHeal',
  toolVersion: 1,
  data: SpotHealData.pending,
);

Future<void> _probe() async {
  await Future<void>.delayed(const Duration(seconds: 2));
  final shaders = await ShaderRegistry.load(ShaderId.all);
  const lw = (_sw + 3) ~/ 4, lh = (_sh + 3) ~/ 4;
  final level = await _image(_texture(lw, lh, 7), lw, lh);
  _log({'event': 'source', 'level': '${lw}x$lh', 'doc': '${_sw}x$_sh'});
  DocRenderExecutor.spotScoreInIsolate = true;
  final docs = <(String, EditDocument)>[
    ('none', _docOf(0, 0)),
    ('c100', _docOf(0, 100)),
    ('n500c100', _docOf(500, 100)),
  ];
  const rFit = 0.015 * _sw; // 90.7 C px：默认笔刷、适应窗口
  final strokes = <(String, RetouchStroke)>[
    ('script', _spot(_sw / 2, _sh / 2, 0.15 * _sw, rFit, 30)),
    ('medium', _spot(_sw / 2, _sh / 2, 0.05 * _sw, rFit, 12)),
    ('dot', _spot(_sw / 2, _sh / 2, 0, rFit, 1)),
    // frame 更细、那一块只盖住一部分的几种（半径小一些的点 / 短笔）
    ('dot_r60', _spot(_sw / 2, _sh / 2, 0, 60, 1)),
    ('short_r60', _spot(_sw / 2, _sh / 2, 300, 60, 8)),
    ('dot_r40', _spot(_sw / 2, _sh / 2, 0, 40, 1)),
    ('short_r40', _spot(_sw / 2, _sh / 2, 240, 40, 8)),
  ];
  for (final (dn, base) in docs) {
    for (final (sn, spot) in strokes) {
      final doc = _withSpot(base, spot);
      final source = CanonicalSource(level, doc.source);
      final frame = DocRenderExecutor.spotSearchFrame(doc.source, spot.stroke);
      final win = spotHealSearchWindow(frame, spot.stroke)!;
      final share = win.area / (frame.width * frame.height);
      // 源图那一层：每次的新缓存里先放进去——在同一个缓存上先搜一次「下面没有修饰」的同一笔（只放进源图那一层）
      final empty = _withSpot(docs.first.$2, spot);
      int? firstMs;
      for (var rep = 0; rep < _reps; rep++) {
        for (final whole in rep.isEven ? const [false, true] : const [true, false]) {
          final cache = TileCache(budgetBytes: 384 << 20);
          DocRenderExecutor.debugSpotWholeLayer = false;
          await DocRenderExecutor(shaders, cache: cache).searchSpotHeal(empty, spot.id, source);
          firstMs ??= DocRenderExecutor.debugSpotSearches.last['sourceMs'] as int?;
          final ex = DocRenderExecutor(shaders, cache: cache);
          DocRenderExecutor.debugSpotWholeLayer = whole;
          final sw = Stopwatch()..start();
          final o = await ex.searchSpotHeal(doc, spot.id, source);
          final total = sw.elapsedMilliseconds;
          final rec = Map<String, Object?>.of(DocRenderExecutor.debugSpotSearches.last);
          // 带缓存再搜一次
          await ex.searchSpotHeal(doc, spot.id, source);
          final again = DocRenderExecutor.debugSpotSearches.last;
          _log({
            'doc': dn,
            'stroke': sn,
            'rep': rep,
            'whole': whole,
            'frame': '${frame.width}x${frame.height}',
            'window': '${win.width}x${win.height}',
            'share': double.parse(share.toStringAsFixed(3)),
            'strokesBelow': rec['strokesBelow'],
            'renderMs': rec['renderMs'],
            'sourceMs': rec['sourceMs'],
            'patches': rec['patchesComputed'],
            'readbackMs': rec['readbackMs'],
            'scoreMs': rec['scoreMs'],
            'totalMs': total,
            'warmRenderMs': again['renderMs'],
            'warmPatches': again['patchesComputed'],
            'firstLevelMs': firstMs,
            'offset': o == null ? null : [o.x, o.y],
          });
          cache.clear();
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }
    }
  }
  DocRenderExecutor.debugSpotWholeLayer = null;
  _log({'event': 'rss', 'maxRssMB': ProcessInfo.maxRss >> 20});
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const Directionality(textDirection: TextDirection.ltr, child: Center(child: Text('spot whole probe'))));
  // 第一帧之后再碰 GPU（与 app 相同）
  WidgetsBinding.instance.addPostFrameCallback((_) async {
    try {
      await _probe();
    } catch (e, st) {
      _log({'event': 'error', 'error': '$e', 'stack': '$st'.split('\n').take(8).join(' | ')});
    }
    debugPrint('SPOTWHOLE DONE');
  });
}
