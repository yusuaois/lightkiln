// Spot heal search: when the area it reads covers the whole frame, as often in fit view, it renders
// whole layers (one pass per segment) and cuts out the area, instead of one patch per unit. The
// pixels must match the path by region byte for byte, so the chosen source is the same.
//
// - For various documents, both paths (`DocRenderExecutor.debugSpotWholeLayer` = false / true)
//   search once with a new cache and once more with the same cache, with equal bytes and offsets.
//   The documents cover 0 / 1 / 100 strokes below, layer opacity < 1, two retouch layers, heal
//   units with membranes, a history brush whose snapshot has denoise, denoise on / off, a frame
//   that is a pyramid level, and both kinds of source.
// - Choice of the path: whole layer when the area covers the frame (`wholeLayer` in the search
//   record), by region when it covers only a part.
// - The whole-layer path matches a whole-layer render of the document below the stroke without a
//   cache.
// - The source level of the search (a frame that is not a pyramid level) is stored as a normal
//   entry: after searches with two frames both are there, and another search with the same frame
//   hits.
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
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

const _w = 1600, _h = 1200;

Uint8List _crop(Uint8List rgba, int w, TileRect r) {
  final out = Uint8List(r.width * r.height * 4);
  for (var y = 0; y < r.height; y++) {
    final from = ((r.top + y) * w + r.left) * 4;
    out.setRange(y * r.width * 4, (y + 1) * r.width * 4, rgba, from);
  }
  return out;
}

RetouchStroke _rs(String id, String tool, List<Vec2> pts, double radius, ToolData data, {double hardness = 0.7}) =>
    RetouchStroke(
      stroke: strokeOf(id, pts, radius: radius, hardness: hardness),
      toolId: tool,
      toolVersion: 1,
      data: data,
    );

RetouchStroke _clone(String id, List<Vec2> pts, double r, Vec2 o) => _rs(id, 'clone', pts, r, OffsetToolData(o));
RetouchStroke _heal(String id, List<Vec2> pts, double r, Vec2 o) => _rs(id, 'heal', pts, r, OffsetToolData(o), hardness: 0.6);

/// The spot heal: a tap (radius [r]) or a short polyline.
RetouchStroke _spot(List<Vec2> pts, double r) => _rs('spot', 'spotHeal', pts, r, SpotHealData.pending, hardness: 0.6);

/// [n] random clone strokes (fixed seed) of various lengths with near and distant sources, all over
/// the image and denser in the middle.
List<RetouchItem> _manyClones(int n, int seed) {
  final rnd = math.Random(seed);
  return [
    for (var i = 0; i < n; i++)
      () {
        final cx = i.isEven ? 300 + rnd.nextDouble() * 1000 : 60 + rnd.nextDouble() * 1480;
        final cy = i.isEven ? 250 + rnd.nextDouble() * 700 : 60 + rnd.nextDouble() * 1080;
        final len = rnd.nextInt(4);
        final pts = [
          for (var k = 0; k <= len; k++) Vec2(cx + 18.0 * k * math.cos(i * 0.7), cy + 18.0 * k * math.sin(i * 0.7)),
        ];
        final far = rnd.nextInt(5) == 0;
        final o = far
            ? Vec2(rnd.nextDouble() * 1200 - 600, rnd.nextDouble() * 800 - 400)
            : Vec2(rnd.nextDouble() * 120 - 60, rnd.nextDouble() * 120 - 60);
        return _clone('c$i', pts, 6 + rnd.nextDouble() * 24, o);
      }(),
  ];
}

EditDocument _doc({
  required List<RetouchLayer> layers,
  bool denoise = false,
  Map<NodeId, Snapshot> snapshots = const {},
}) => EditDocument(
  source: sourceOf(_w, _h),
  develop: denoise ? const DevelopParams(denoiseLuma: 50, denoiseColor: 40) : const DevelopParams(),
  retouch: RetouchStack(layers: layers),
  snapshots: snapshots,
);

RetouchLayer _layer(String id, List<RetouchItem> strokes, {double opacity = 1}) =>
    RetouchLayer(id: NodeId(id), strokes: strokes, opacity: opacity);

/// A tap with radius 60 (frame 640×480, the area covers the whole frame).
final _dot = _spot(const [Vec2(800, 600)], 60);

/// A long polyline with radius 16 (frame 800×600, exactly level 1 of the pyramid); the area covers
/// the whole frame.
final _long = _spot(const [Vec2(560, 520), Vec2(700, 560), Vec2(860, 540), Vec2(1040, 600)], 16);

void main() {
  late ShaderRegistry shaders;
  late ui.Image image, level;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, seed: 21, sensorNoise: 3);
    level = await rawShownOf(shaders, image);
  });

  tearDownAll(() {
    DocRenderExecutor.debugSpotInput = null;
    DocRenderExecutor.debugSpotWholeLayer = null;
    DocRenderExecutor.spotScoreInIsolate = true;
    image.dispose();
    level.dispose();
  });

  tearDown(() {
    DocRenderExecutor.debugSpotInput = null;
    DocRenderExecutor.debugSpotWholeLayer = null;
  });

  /// Searches once on [ex] with the given [path] (true = whole layer, false = by region) and
  /// returns the bytes read back, the area and the offset.
  Future<({Uint8List rgba, TileRect window, Vec2? offset, bool whole})> search(
    DocRenderExecutor ex,
    EditDocument doc,
    CanonicalSource source, {
    bool? path,
  }) async {
    Uint8List? got;
    TileRect? window;
    DocRenderExecutor.debugSpotInput = (px, f, win) {
      got = px;
      window = win;
    };
    DocRenderExecutor.debugSpotWholeLayer = path;
    final offset = await ex.searchSpotHeal(doc, _dot.id, source);
    DocRenderExecutor.debugSpotInput = null;
    DocRenderExecutor.debugSpotWholeLayer = null;
    final rec = DocRenderExecutor.debugSpotSearches.last;
    return (rgba: got!, window: window!, offset: offset, whole: rec['wholeLayer'] as bool);
  }

  int diffBytes(Uint8List a, Uint8List b) {
    expect(a.length, b.length);
    var d = 0;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) d++;
    }
    return d;
  }

  // (name, document, stroke)
  final otherHeal = _heal('h1', const [Vec2(760, 640), Vec2(860, 620)], 20, const Vec2(-160, 70));
  final snapRetouch = RetouchStack(
    layers: [
      _layer('s_main', [
        _clone('sc', const [Vec2(820, 560), Vec2(880, 600)], 22, const Vec2(-120, 40)),
      ]),
    ],
  );
  final cases = <(String, EditDocument Function(RetouchStroke), RetouchStroke)>[
    ('no retouch below', (s) => _doc(layers: [_layer('r1', [s])]), _dot),
    ('1 clone below', (s) => _doc(layers: [_layer('r1', [..._manyClones(1, 1), s])]), _dot),
    ('100 clones below', (s) => _doc(layers: [_layer('r1', [..._manyClones(100, 2), s])]), _dot),
    ('100 clones below, denoise', (s) => _doc(layers: [_layer('r1', [..._manyClones(100, 3), s])], denoise: true), _dot),
    (
      'layer of the stroke with opacity 0.6 (the search takes it as opaque), layer below with opacity 0.5',
      (s) => _doc(
        layers: [
          _layer('r0', _manyClones(12, 4), opacity: 0.5),
          _layer('r1', [..._manyClones(8, 5), s], opacity: 0.6),
        ],
      ),
      _dot,
    ),
    (
      'two retouch layers',
      (s) => _doc(
        layers: [
          _layer('r0', _manyClones(20, 6)),
          _layer('r1', [..._manyClones(20, 7), s]),
        ],
      ),
      _dot,
    ),
    (
      'heal units with membranes (two strokes, one with a distant source), denoise',
      (s) => _doc(
        layers: [
          _layer('r1', [
            ..._manyClones(6, 8),
            otherHeal,
            _heal('h2', const [Vec2(1400, 1000), Vec2(1450, 1040)], 14, const Vec2(-900, -700)),
            s,
          ]),
        ],
        denoise: true,
      ),
      _dot,
    ),
    (
      'history brush (snapshot with denoise), document without denoise',
      (s) => _doc(
        layers: [
          _layer('r1', [
            ..._manyClones(6, 9),
            _rs('hb', 'history', const [Vec2(700, 520), Vec2(900, 560)], 40, const HistoryToolData(snapshotId: NodeId('h_snap'))),
            s,
          ]),
        ],
        snapshots: {
          const NodeId('h_snap'): HistorySnapshot(
            label: 'snap',
            at: DateTime.utc(2026, 11, 1),
            fromRevision: 1,
            develop: const DevelopParams(denoiseLuma: 30),
            retouch: snapRetouch,
          ),
        },
      ),
      _dot,
    ),
    ('frame is level 1 of the pyramid, denoise, 30 strokes below', (s) => _doc(layers: [_layer('r1', [..._manyClones(30, 10), s])], denoise: true), _long),
  ];

  group('both paths read back the same bytes and choose the same offset (new cache, and once more with the same cache)', () {
    for (final (name, make, spot) in cases) {
      for (final raw in [false, true]) {
        test('$name; ${raw ? 'full-size pixels + a reduced level' : 'one image'}', () async {
          final doc = make(spot);
          final source = raw ? CanonicalSource(level, doc.source) : CanonicalSource(image, doc.source);
          final frame = DocRenderExecutor.spotSearchFrame(doc.source, spot.stroke);
          final win = spotHealSearchWindow(frame, spot.stroke)!;
          expect(win, TileRect(0, 0, frame.width, frame.height), reason: 'in these cases the area covers the whole frame');
          // Half of the cases score in an isolate and half in place.
          DocRenderExecutor.spotScoreInIsolate = raw;
          addTearDown(() => DocRenderExecutor.spotScoreInIsolate = true);

          final cacheR = TileCache(budgetBytes: 512 << 20), cacheW = TileCache(budgetBytes: 512 << 20);
          final exR = DocRenderExecutor(shaders, cache: cacheR), exW = DocRenderExecutor(shaders, cache: cacheW);
          final region = await search(exR, doc, source, path: false);
          final whole = await search(exW, doc, source, path: true);
          expect(region.whole, isFalse);
          expect(whole.whole, isTrue);
          expect(whole.window, region.window);
          final d = diffBytes(whole.rgba, region.rgba);
          expect(d, 0, reason: 'the area read back by the whole-layer path (${whole.window}, frame ${frame.width}×${frame.height}) differs from the path by region in $d bytes');
          expect(whole.offset, region.offset, reason: 'the chosen source differs');
          expect(region.offset, isNotNull);

          // Search again with the same cache, which has the retouched whole layer or the patches.
          final region2 = await search(exR, doc, source, path: false);
          final whole2 = await search(exW, doc, source, path: true);
          expect(diffBytes(region2.rgba, region.rgba), 0, reason: 'by region, with the cache');
          expect(diffBytes(whole2.rgba, region.rgba), 0, reason: 'whole layer, with the cache');
          expect(whole2.offset, region.offset);
          expect(region2.offset, region.offset);
          cacheR.clear();
          cacheW.clear();
        });
      }
    }
  });

  test('choice of the path: whole layer when at least half of the units have to be computed by region and the area is at least a quarter of the frame, or when the whole layer is cached (same bytes)', () async {
    final source = CanonicalSource(image, sourceOf(_w, _h));
    DocRenderExecutor.spotScoreInIsolate = false;
    addTearDown(() => DocRenderExecutor.spotScoreInIsolate = true);
    bool lastWhole() => DocRenderExecutor.debugSpotSearches.last['wholeLayer']! as bool;

    // The area covers the whole frame and all 10 strokes below have to be computed: whole layer.
    final full = _doc(layers: [_layer('r1', [..._manyClones(10, 11), _dot])]);
    final a = await search(DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 512 << 20)), full, source);
    expect(a.whole, isTrue);

    // Radius 6: the frame is full size and the area is only the surroundings of the stroke (less
    // than a quarter of the frame): by region.
    final small = _spot(const [Vec2(800, 600)], 6);
    final part = _doc(layers: [_layer('r1', [..._manyClones(10, 11), small])]);
    final frame = DocRenderExecutor.spotSearchFrame(part.source, small.stroke);
    final win = spotHealSearchWindow(frame, small.stroke)!;
    expect(win.area * 4, lessThan(frame.width * frame.height));
    final ex = DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 512 << 20));
    Uint8List? got;
    DocRenderExecutor.debugSpotInput = (px, _, _) => got = px;
    final o = await ex.searchSpotHeal(part, small.id, source);
    expect(lastWhole(), isFalse);
    final viaWhole = await search(DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 512 << 20)), part, source, path: true);
    expect(diffBytes(viaWhole.rgba, got!), 0);
    expect(viaWhole.offset, o);
    // After a whole-layer search on the same cache the retouched whole layer is there, so the rule
    // chooses it too and takes it from the cache.
    await search(ex, part, source, path: true);
    DocRenderExecutor.debugSpotInput = (px, _, _) => got = px;
    expect(await ex.searchSpotHeal(part, small.id, source), o);
    expect(lastWhole(), isTrue, reason: 'the retouched whole layer of this frame is cached');
    expect(diffBytes(viaWhole.rgba, got!), 0);

    // The area is more than a quarter of the frame, but the strokes below are all at the opposite
    // corner, so nothing has to be computed by region: by region.
    final corner = _spot(const [Vec2(80, 80)], 40);
    final far = [
      for (var i = 0; i < 20; i++)
        _clone('f$i', [Vec2(1300 + 10.0 * (i % 5), 900 + 12.0 * (i ~/ 5))], 12, const Vec2(-40, -30)),
    ];
    expect(far, hasLength(20));
    final cornerDoc = _doc(layers: [_layer('r1', [...far, corner])]);
    final cf = DocRenderExecutor.spotSearchFrame(cornerDoc.source, corner.stroke);
    final cw = spotHealSearchWindow(cf, corner.stroke)!;
    expect(cw.area * 4, greaterThanOrEqualTo(cf.width * cf.height), reason: 'the area is at least a quarter');
    final regionPick = await search(DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 512 << 20)), cornerDoc, source);
    expect(regionPick.whole, isFalse, reason: 'less than half of the units have to be computed');
    final forced = await search(DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 512 << 20)), cornerDoc, source, path: true);
    expect(diffBytes(forced.rgba, regionPick.rgba), 0);
    expect(forced.offset, regionPick.offset);
  });

  test('the source level of the search (a frame that is not a pyramid level) is stored as a normal entry; the next search with the same frame hits', () async {
    DocRenderExecutor.spotScoreInIsolate = false;
    addTearDown(() => DocRenderExecutor.spotScoreInIsolate = true);
    // Radius 12 gives a frame of 1067×800 and radius 20 one of 640×480. Neither is a pyramid level
    // of 1600×1200 (800×600, 400×300, …).
    final a = _spot(const [Vec2(780, 600), Vec2(840, 630)], 12);
    final b = _rs('spot_b', 'spotHeal', const [Vec2(500, 400)], 20, SpotHealData.pending, hardness: 0.6);
    EditDocument docOf(RetouchStroke s) => _doc(layers: [_layer('r1', [..._manyClones(6, 14), s])]);
    final levels = {for (var m = 0, w = _w, h = _h; m < 12; m++, w = (w + 1) ~/ 2, h = (h + 1) ~/ 2) (w, h)};
    // A pixel of a wide-range image takes two texels.
    int widthOf(int texels) => kWideGain == null ? texels : texels ~/ 2;
    List<String> searchLevels(TileCache c) => [
      for (final e in c.sizesOf(CacheKind.sourceLevel))
        if (!e.region && !levels.contains((widthOf(e.width), e.height))) '${widthOf(e.width)}x${e.height}',
    ];
    final cache = TileCache(budgetBytes: 512 << 20);
    final ex = DocRenderExecutor(shaders, cache: cache);
    final source = CanonicalSource(image, sourceOf(_w, _h));
    final got = <Vec2?>[];
    got.add(await ex.searchSpotHeal(docOf(a), a.id, source));
    expect(searchLevels(cache), ['1067x800']);
    got.add(await ex.searchSpotHeal(docOf(b), b.id, source));
    expect(searchLevels(cache)..sort(), ['1067x800', '640x480']);
    // Search again with the same frame: a hit.
    got.add(await ex.searchSpotHeal(docOf(b), b.id, source));
    expect(DocRenderExecutor.debugSpotSearches.last['levelCachedBefore'], isTrue);
    // Back to the first frame: also a hit, with the same source.
    got.add(await ex.searchSpotHeal(docOf(a), a.id, source));
    expect(DocRenderExecutor.debugSpotSearches.last['levelCachedBefore'], isTrue);
    cache.clear();
    expect(got.every((o) => o != null), isTrue);
    expect(got[0], got[3]);
  });

  test('the whole-layer path matches the same area of a whole-layer render of the document below the stroke (without a cache)', () async {
    final doc = _doc(layers: [_layer('r1', [..._manyClones(40, 12), otherHeal, _dot])], denoise: true);
    final source = CanonicalSource(level, doc.source);
    final frame = DocRenderExecutor.spotSearchFrame(doc.source, _dot.stroke);
    final input = DocRenderExecutor.spotSearchInput(doc, _dot.id)!;
    final ref = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: input.below,
        purpose: DocPurpose.historySnapshot,
        source: source,
        canonicalFrame: frame,
      ),
    );
    final refRgba = await resultBytes(shaders, ref.image, frame.width);
    ref.dispose();
    DocRenderExecutor.spotScoreInIsolate = false;
    addTearDown(() => DocRenderExecutor.spotScoreInIsolate = true);
    final got = await search(DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 512 << 20)), doc, source);
    expect(got.whole, isTrue);
    expect(diffBytes(got.rgba, _crop(refRgba, frame.width, got.window)), 0);
  });
}
