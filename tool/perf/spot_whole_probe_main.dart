// Compares both render paths of the spot heal search, by whole layer and by region
// (`DocRenderExecutor.debugSpotWholeLayer` = true / false), in one process (profile build).
//
// - Documents: the synthetic documents migrated to v2, with no other retouch, 100 clone strokes, or
//   500 local strokes + 100 clone strokes. The search only looks at retouch layers, so local
//   adjustments are not a part of its document.
// - Source: 6048×4024, holding level 2 of the pyramid (1512×1006, a synthetic texture like a
//   photo), as after opening a 24 MP RAW in the app.
// - Strokes in fit view with the default spot heal brush (0.015 × output width = 90.7 C pixels):
//   the usual one of the scripts (0.15 of the width, 30 points), a medium one (0.05 of the width)
//   and a tap. Some taps have another radius, so that the area covers another share of the frame.
//
// Both paths alternate [_reps] times per case, each with a new cache that only has the source
// level, as in the app from the second stroke with the same frame on. Another search then runs with
// the same cache. Prints a line `SPOTWHOLE {json}` per result and `SPOTWHOLE DONE` at the end.
//
//   fvm flutter run --profile -d <device> tool/perf/spot_whole_probe_main.dart
//
// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/persistence/migrations/v1_to_v2.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/retouch/spot_heal_search.dart';

import 'synthetic_doc.dart';

const _sw = 6048, _sh = 4024;
const _reps = 5;

void _log(Map<String, Object?> m) => debugPrint('SPOTWHOLE ${jsonEncode(m)}');

/// Synthetic texture like a photo (gradient + three octaves of value noise + noise per pixel).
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

/// Adds spot heal stroke [s], without a source, to the end of the document, in the last retouch
/// layer or a new one if there is none.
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
  const rFit = 0.015 * _sw; // 90.7 C pixels: default brush in fit view.
  final strokes = <(String, RetouchStroke)>[
    ('script', _spot(_sw / 2, _sh / 2, 0.15 * _sw, rFit, 30)),
    ('medium', _spot(_sw / 2, _sh / 2, 0.05 * _sw, rFit, 12)),
    ('dot', _spot(_sw / 2, _sh / 2, 0, rFit, 1)),
    // Cases with a finer frame, where the area covers only a part of it (taps and short strokes
    // with a smaller radius).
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
      // Put the source level into each new cache first, by a search with the same stroke and no
      // retouch below on that cache.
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
          // Search again with the cache.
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
  // Touch the GPU only after the first frame, as the app does.
  WidgetsBinding.instance.addPostFrameCallback((_) async {
    try {
      await _probe();
    } catch (e, st) {
      _log({'event': 'error', 'error': '$e', 'stack': '$st'.split('\n').take(8).join(' | ')});
    }
    debugPrint('SPOTWHOLE DONE');
  });
}
