// Spot heal search renders only the area around the stroke and scores in an isolate. It must choose
// the same source as rendering the whole layer and scoring the full image.
//
// - Scoring: with only the area that the search reads, the offset is the same as with the full
//   image, and the same as with the earlier scoring function kept in
//   `helpers/spot_heal_search_head.dart`.
// - Executor: the pixels read back match, byte for byte, the same area of a whole-layer render of
//   the document below the stroke (same frame, no cache), and so does the offset. The documents
//   cover small radii (full-size frame), large radii (a frame that is not a pyramid level, finer or
//   coarser than the image at hand), strokes in the middle, at edges and in corners, taps and
//   polylines, existing retouch below, denoise, and both kinds of source (one image, or full-size
//   pixels + a reduced level like a RAW).
// - Searching again with the cache (source regions and patches of the last search) gives the same
//   offset.
// - On a flat image all candidates have the same score and the first one wins, as documented.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/retouch/spot_heal_search.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/spot_heal_search_head.dart';

const _w = 1600, _h = 1200;

Future<Uint8List> _bytes(ui.Image img) async =>
    (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();

Uint8List _crop(Uint8List rgba, int w, TileRect r) {
  final out = Uint8List(r.width * r.height * 4);
  for (var y = 0; y < r.height; y++) {
    final from = ((r.top + y) * w + r.left) * 4;
    out.setRange(y * r.width * 4, (y + 1) * r.width * 4, rgba, from);
  }
  return out;
}

RetouchStroke _spot(String id, List<Vec2> pts, double radius) => RetouchStroke(
  stroke: strokeOf(id, pts, radius: radius, hardness: 0.6),
  toolId: 'spotHeal',
  toolVersion: 1,
  data: SpotHealData.pending,
);

/// Existing retouch strokes: two clone and two heal strokes, one in the middle of the image and one
/// with a distant source.
List<RetouchItem> _others() => [
  RetouchStroke(
    stroke: strokeOf('o_clone', const [Vec2(700, 560), Vec2(820, 600), Vec2(900, 640)], radius: 26, hardness: 0.7),
    toolId: 'clone',
    toolVersion: 1,
    data: const OffsetToolData(Vec2(140, -90)),
  ),
  RetouchStroke(
    stroke: strokeOf('o_heal', const [Vec2(760, 640), Vec2(860, 620)], radius: 20, hardness: 0.6),
    toolId: 'heal',
    toolVersion: 1,
    data: const OffsetToolData(Vec2(-160, 70)),
  ),
  RetouchStroke(
    stroke: strokeOf('o_far', const [Vec2(120, 110), Vec2(180, 150)], radius: 18, hardness: 0.8),
    toolId: 'clone',
    toolVersion: 1,
    data: const OffsetToolData(Vec2(900, 700)),
  ),
  RetouchStroke(
    stroke: strokeOf('o_heal2', const [Vec2(1480, 1090), Vec2(1530, 1120)], radius: 14, hardness: 0.6),
    toolId: 'heal',
    toolVersion: 1,
    data: const OffsetToolData(Vec2(-300, -260)),
  ),
];

EditDocument _doc(RetouchStroke spot, {bool others = false, bool denoise = false}) => EditDocument(
  source: sourceOf(_w, _h),
  develop: denoise ? const DevelopParams(denoiseLuma: 50, denoiseColor: 40) : const DevelopParams(),
  retouch: RetouchStack(
    layers: [
      RetouchLayer(id: const NodeId('r_main'), strokes: [if (others) ..._others(), spot]),
    ],
  ),
);

void main() {
  late ShaderRegistry shaders;
  late ui.Image image, level;
  late Uint8List rgba;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, seed: 11, sensorNoise: 3);
    rgba = await _bytes(image);
    level = await rawShownOf(shaders, image);
  });

  tearDownAll(() {
    DocRenderExecutor.debugSpotInput = null;
    DocRenderExecutor.spotScoreInIsolate = true;
    image.dispose();
    level.dispose();
  });

  test('scoring: with only the area that the search reads it matches the full image; same offsets as the earlier scoring function', () {
    final frame = RasterFrame.covering(_w.toDouble(), _h.toDouble(), _w, _h);
    final half = RasterFrame.covering(_w.toDouble(), _h.toDouble(), _w ~/ 2, _h ~/ 2);
    final halfRgba = Uint8List((_w ~/ 2) * (_h ~/ 2) * 4);
    for (var y = 0; y < _h ~/ 2; y++) {
      for (var x = 0; x < _w ~/ 2; x++) {
        final o = (y * (_w ~/ 2) + x) * 4, i = (2 * y * _w + 2 * x) * 4;
        halfRgba.setRange(o, o + 4, rgba, i);
      }
    }
    final cases = <(String, RasterFrame, Uint8List, Stroke)>[
      ('tap, radius 6, middle of the image', frame, rgba, strokeOf('a', const [Vec2(800, 600)], radius: 6)),
      ('polyline, radius 7.5', frame, rgba, strokeOf('b', const [Vec2(500, 420), Vec2(540, 450), Vec2(600, 440)], radius: 7.5)),
      ('top left corner', frame, rgba, strokeOf('c', const [Vec2(9, 12), Vec2(30, 20)], radius: 5)),
      ('bottom right corner', frame, rgba, strokeOf('d', const [Vec2(1590, 1188)], radius: 8)),
      ('long stroke at the bottom edge', frame, rgba, strokeOf('e', const [Vec2(300, 1192), Vec2(420, 1180), Vec2(520, 1195)], radius: 4)),
      ('radius 1 (thinnest)', frame, rgba, strokeOf('f', const [Vec2(1000, 300), Vec2(1010, 310)], radius: 1)),
      ('reduced frame, radius 16', half, halfRgba, strokeOf('g', const [Vec2(700, 500), Vec2(900, 560)], radius: 16)),
      ('reduced frame, radius 40, at the edge', half, halfRgba, strokeOf('h', const [Vec2(60, 700), Vec2(100, 900)], radius: 40)),
    ];
    for (final (name, f, px, stroke) in cases) {
      final head = searchSpotHealOffsetHead(rgba: px, frame: f, stroke: stroke);
      final whole = searchSpotHealOffset(rgba: px, frame: f, stroke: stroke);
      final win = spotHealSearchWindow(f, stroke)!;
      final part = searchSpotHealOffset(rgba: _crop(px, f.width, win), frame: f, stroke: stroke, window: win);
      expect(head, isNotNull, reason: name);
      expect(whole, head, reason: '$name: differs from the earlier scoring function on the full image');
      expect(part, head, reason: '$name: differs when given only the area ($win)');
    }
  });

  group('executor: the area read back matches the same area of a whole-layer render, and so does the chosen offset', () {
    // (name, stroke, other retouch below, denoise)
    final cases = <(String, RetouchStroke, bool, bool)>[
      ('radius 6 (full-size frame), middle of the image, tap', _spot('s', const [Vec2(800, 600)], 6), false, false),
      ('radius 7.9, polyline, clone / heal below', _spot('s', const [Vec2(760, 590), Vec2(800, 610), Vec2(850, 600)], 7.9), true, false),
      ('radius 5, top left corner, retouch below', _spot('s', const [Vec2(140, 120), Vec2(160, 140)], 5), true, false),
      ('radius 8, bottom right corner', _spot('s', const [Vec2(1588, 1186)], 8), true, false),
      ('radius 6, denoise, retouch below', _spot('s', const [Vec2(830, 615), Vec2(870, 630)], 6), true, true),
      ('radius 12 (frame 1067×800, finer than the image at hand), retouch below', _spot('s', const [Vec2(780, 600), Vec2(840, 630)], 12), true, false),
      ('radius 12, top edge, denoise', _spot('s', const [Vec2(900, 14), Vec2(960, 20)], 12), false, true),
      ('radius 30 (frame 640×480, coarser than the image at hand), retouch below', _spot('s', const [Vec2(800, 610), Vec2(900, 650)], 30), true, false),
      ('radius 80, left edge, tap', _spot('s', const [Vec2(70, 600)], 80), true, false),
    ];
    for (final (name, spot, others, denoise) in cases) {
      for (final raw in [false, true]) {
        test('$name; ${raw ? 'full-size pixels + a reduced level' : 'one image'}', () async {
          final doc = _doc(spot, others: others, denoise: denoise);
          final source = raw ? CanonicalSource(level, doc.source) : CanonicalSource(image, doc.source);
          final frame = DocRenderExecutor.spotSearchFrame(doc.source, spot.stroke);

          // Reference: render the document below the stroke as a whole layer without a cache, read
          // it all back and use the earlier scoring function.
          final input = DocRenderExecutor.spotSearchInput(doc, spot.id)!;
          final whole = await DocRenderExecutor(shaders).render(
            DocRenderRequest(
              document: input.below,
              purpose: DocPurpose.historySnapshot,
              source: source,
              canonicalFrame: frame,
            ),
          );
          final wholeRgba = await resultBytes(shaders, whole.image, frame.width);
          whole.dispose();
          final want = searchSpotHealOffsetHead(rgba: wholeRgba, frame: frame, stroke: spot.stroke);

          Uint8List? got;
          TileRect? window;
          DocRenderExecutor.debugSpotInput = (px, f, win) {
            expect(f.width, frame.width);
            expect(f.height, frame.height);
            got = px;
            window = win;
          };
          // Half of the cases score in an isolate and half in place; both should agree.
          DocRenderExecutor.spotScoreInIsolate = raw;
          final cache = TileCache(budgetBytes: 512 << 20);
          final ex = DocRenderExecutor(shaders, cache: cache);
          final offset = await ex.searchSpotHeal(doc, spot.id, source);
          DocRenderExecutor.debugSpotInput = null;

          expect(window, spotHealSearchWindow(frame, spot.stroke));
          final ref = _crop(wholeRgba, frame.width, window!);
          var diff = 0;
          for (var i = 0; i < ref.length; i++) {
            if (ref[i] != got![i]) diff++;
          }
          expect(diff, 0, reason: 'the area read back by the search ($window, frame ${frame.width}×${frame.height}) differs from the whole-layer render in $diff bytes');
          expect(offset, want, reason: 'the chosen source differs from the whole-layer path');
          expect(offset, isNotNull);

          // Search again with the cache of the last search.
          final again = await ex.searchSpotHeal(doc, spot.id, source);
          expect(again, want, reason: 'searching again with the cache chose another source');
          cache.clear();
        });
      }
    }
  });

  test('on a flat image all candidates have the same score: the first one wins; only the area matches the full image', () {
    const w = 400, h = 300;
    final flat = Uint8List(w * h * 4);
    for (var i = 0; i < w * h; i++) {
      flat[i * 4] = 131;
      flat[i * 4 + 1] = 127;
      flat[i * 4 + 2] = 119;
      flat[i * 4 + 3] = 255;
    }
    final frame = RasterFrame.covering(w.toDouble(), h.toDouble(), w, h);
    final stroke = strokeOf('t', const [Vec2(200, 150)], radius: 6);
    final whole = searchSpotHealOffset(rgba: flat, frame: frame, stroke: stroke);
    final win = spotHealSearchWindow(frame, stroke)!;
    final part = searchSpotHealOffset(rgba: _crop(flat, w, win), frame: frame, stroke: stroke, window: win);
    expect(part, whole);
    // All scores are 0, so the first candidate in scan order wins: the leftmost one in the top row.
    expect(whole, isNotNull);
    expect(whole!.y, lessThan(0));
    final again = searchSpotHealOffset(rgba: flat, frame: frame, stroke: stroke);
    expect(again, whole);
  });
}
