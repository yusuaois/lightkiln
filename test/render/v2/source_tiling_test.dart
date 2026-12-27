// Source in blocks: with the full-size pixels in memory (SourcePixels) the executor uploads only
// the blocks it needs, and a full-size texture of the whole layer never exists. Also in the seam
// group of the device suite.
//
// - The result is bit-identical to using the full-size image as the source: tiles, whole image and
//   batches (export), with denoise, retouch, geometry and local adjustments, with and without a
//   cache.
// - Full-size tiles upload far fewer pixels than the whole layer.
// - A level finer than the small image at hand, composed from reduced blocks, matches reducing the
//   whole image level by level.
// - Releasing the pixels during a render: the render finishes and holds the memory until then.
//   Afterwards the keys of levels finer than the small image change.
// - Preparing the next finer level when idle: later renders upload no pixels and are bit-identical.
//   The entry starts with prefetch priority and gets its normal one when used. It is skipped when
//   not needed, and a cancel leaves nothing.
// - Levels between full size and the small image upload only the used blocks too, or use the whole
//   level if it is cached.
// - Pixels that arrive later (an image from the decode cache is decoded when needed): the identity
//   of the source stays and results on the level of the small image are still hits. Finer levels
//   are computed again from the pixels.
// - A canonical layer that is not a pyramid level (spot heal search) also uploads only the used
//   block. With a slightly different brush size or another level, the full-size block comes from
//   the cache.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/source_pixels.dart';
import 'package:lightkiln/render/source_pyramid.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

// Odd sides: the last column or row of a level covers only one texel.
const int kW = 777, kH = 515;

bool _equal(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image full;
  late ui.Image level2;
  late SourcePixels pixels;
  final info = sourceOf(kW, kH);

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    full = await photoLikeSource(kW, kH, sensorNoise: 0.02);
    pixels = SourcePixels.copyOf(await _bytes(full), kW, kH);
    // The small image at hand is level 2 of the pyramid, made the same way as in the image state.
    final l1 = await pyramidDown(shaders, full);
    level2 = await pyramidDown(shaders, l1);
    l1.dispose();
  });
  tearDownAll(() {
    full.dispose();
    level2.dispose();
    pixels.release();
  });
  setUp(() {
    TileLayer.debugTileEdge = 128;
    TileLayer.debugSingleTileMaxEdge = 128;
    DocRenderExecutor.debugSourceBlock = 256;
    addTearDown(() {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
      DocRenderExecutor.debugSourceBlock = null;
    });
  });

  /// Reference: the whole image at full size.
  CanonicalSource whole() => CanonicalSource(full, info);

  /// The two kinds of source in blocks: small image + pixels (in the UI), and only pixels (export).
  List<(String, CanonicalSource)> tiled() => [
    ('small image + pixels', CanonicalSource(level2, info, pixels: pixels)),
    ('only pixels', CanonicalSource.fromPixels(pixels, info)),
  ];

  DocRenderRequest req(EditDocument d, CanonicalSource s, {int? lod, DocPurpose purpose = DocPurpose.viewport}) =>
      DocRenderRequest(document: d, purpose: purpose, source: s, outputLod: lod);

  Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor ex, EditDocument d, CanonicalSource s, int lod) async {
    final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, lod);
    final out = <TileId, Uint8List>{};
    final images = <TileId, ui.Image>{};
    await ex.renderTiles(req(d, s, lod: lod), layer.tiles, (id, img) => images[id] = img);
    for (final e in images.entries) {
      out[e.key] = await _bytes(e.value);
      e.value.dispose();
    }
    return out;
  }

  final docs = sampleDocs(kW, kH);
  const names = ['neutral', 'develop', 'lens', 'crop', 'locals', 'retouch', 'denoise', 'everything'];

  for (final name in names) {
    test('$name: tiles and whole image are bit-identical to using the whole source', () async {
      final d = docs[name]!;
      for (final lod in [0, 1, 2]) {
        final ref = await tiles(DocRenderExecutor(shaders), d, whole(), lod);
        final refWhole = await DocRenderExecutor(shaders).render(req(d, whole(), lod: lod));
        final refBytes = await _bytes(refWhole.image);
        refWhole.dispose();
        for (final (label, s) in tiled()) {
          for (final cached in [false, true]) {
            final cache = cached ? TileCache() : null;
            final ex = DocRenderExecutor(shaders, cache: cache);
            // With the cache, render twice: what comes from the cache must be the same too.
            for (var pass = 0; pass < (cached ? 2 : 1); pass++) {
              final got = await tiles(ex, d, s, lod);
              expect(got.keys.toSet(), ref.keys.toSet());
              for (final id in ref.keys) {
                expect(got[id], ref[id], reason: '$name LOD $lod $label cache $cached round $pass: $id');
              }
            }
            final w = await ex.render(req(d, s, lod: lod));
            expect(await _bytes(w.image), refBytes, reason: '$name LOD $lod $label cache $cached: whole image');
            w.dispose();
            cache?.clear();
          }
        }
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  test('batches (the entry for export) are bit-identical to using the whole source', () async {
    for (final name in ['everything', 'retouch', 'denoise']) {
      final d = docs[name]!;
      final layer = DocRenderExecutor.outputLayer(d, DocPurpose.export, 0);
      final rects = [for (final id in layer.tiles) layer.rectOf(id)];
      Future<List<Uint8List>> run(CanonicalSource s) async {
        final out = <Uint8List>[];
        for (var i = 0; i < rects.length; i += 3) {
          final batch = rects.sublist(i, i + 3 > rects.length ? rects.length : i + 3);
          // The image is valid only during the callback.
          await DocRenderExecutor(shaders).renderRegions(
            req(d, s, purpose: DocPurpose.export),
            [batch],
            (rect, img) async => out.add(await _bytes(img)),
          );
        }
        return out;
      }

      final ref = await run(whole());
      final got = await run(CanonicalSource.fromPixels(pixels, info));
      expect(got.length, ref.length);
      for (var i = 0; i < ref.length; i++) {
        expect(got[i], ref[i], reason: '$name block $i');
      }
    }
  }, timeout: const Timeout(Duration(minutes: 10)));

  test('full-size tiles upload only the blocks they need, not the whole image', () async {
    final d = docs['develop']!;
    final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0);
    // The tile at the top left needs 512×512 after aligning outward to 512. The image is only
    // 777×515, so tiles in the middle would need its full width.
    final one = [layer.tiles.first];
    final ex = DocRenderExecutor(shaders, cache: TileCache());
    addTearDown(ex.cache!.clear);
    final before = SourcePixels.debugUploadedPixels;
    final images = <ui.Image>[];
    await ex.renderTiles(req(d, CanonicalSource(level2, info, pixels: pixels), lod: 0), one, (_, img) => images.add(img));
    final uploaded = SourcePixels.debugUploadedPixels - before;
    expect(uploaded, greaterThan(0));
    expect(uploaded, lessThanOrEqualTo(512 * 512), reason: 'a tile of 128: the upload is aligned to 512 and is not the whole image');
    expect(uploaded, lessThan(kW * kH));
    // Draw the same region again with other parameters: from the cache, without another upload.
    final graded = d.copyWith(develop: d.develop.copyWith(exposure: d.develop.exposure + 0.3));
    final again = SourcePixels.debugUploadedPixels;
    await ex.renderTiles(req(graded, CanonicalSource(level2, info, pixels: pixels), lod: 0), one, (_, img) => images.add(img));
    expect(SourcePixels.debugUploadedPixels - again, 0);
    for (final img in images) {
      img.dispose();
    }
  });

  test('levels finer than the small image: composed from reduced full-size blocks matches reducing the whole image level by level', () async {
    final d = docs['neutral']!;
    for (final block in [64, 256, 2048]) {
      DocRenderExecutor.debugSourceBlock = block;
      for (final lod in [1, 2, 3]) {
        final a = await DocRenderExecutor(shaders).render(req(d, whole(), lod: lod));
        final b = await DocRenderExecutor(shaders).render(req(d, CanonicalSource.fromPixels(pixels, info), lod: lod));
        expect(await _bytes(b.image), await _bytes(a.image), reason: 'block $block, LOD $lod');
        a.dispose();
        b.dispose();
      }
    }
  });

  test('releasing the pixels during a render: the render finishes and holds the memory until then; afterwards the keys of finer levels change', () async {
    final d = docs['develop']!;
    final own = SourcePixels.copyOf(await _bytes(full), kW, kH);
    final src = CanonicalSource(level2, info, pixels: own);
    final idBefore = src.identity;
    final fineBefore = DocRenderExecutor.sourceKeyFor(src, kW, kH);
    final ref = await tiles(DocRenderExecutor(shaders), d, whole(), 0);
    final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0);
    final images = <TileId, ui.Image>{};
    final live = SourcePixels.debugLiveCount;
    final rendering = DocRenderExecutor(shaders).renderTiles(req(d, src, lod: 0), layer.tiles, (id, img) => images[id] = img);
    own.release(); // The owner lets go (another source).
    expect(own.isFreed, isFalse, reason: 'the running render still holds it');
    await rendering;
    expect(own.isFreed, isTrue);
    expect(SourcePixels.debugLiveCount, live - 1);
    for (final e in images.entries) {
      expect(await _bytes(e.value), ref[e.key], reason: '${e.key}');
      e.value.dispose();
    }
    expect(src.pixels, isNull);
    // The identity of the source does not depend on the pixels. Only levels finer than the small
    // image are other content.
    expect(src.identity, idBefore);
    expect(
      DocRenderExecutor.sourceKeyFor(src, kW, kH),
      isNot(fineBefore),
      reason: 'without full-size pixels, finer levels can only be enlarged from the small image, which is other content',
    );
    expect(DocRenderExecutor.sourceKeyFor(src, level2.width, level2.height), src.identity, reason: 'the level of the small image is not affected');
  });

  test('full-size pixels arrive later: the identity stays and results on the level of the small image are hits; finer levels are computed again from the pixels', () async {
    // A separate handle of the small image whose pixels are attached later, like a RAW from the
    // decode cache in the image state.
    final shown = level2.clone();
    final late = SourcePixels.copyOf(await _bytes(full), kW, kH);
    addTearDown(() {
      SourcePixels.attach(shown, null);
      shown.dispose();
      late.release();
    });
    final cache = TileCache(availableMemory: () => null);
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache);
    for (final name in ['develop', 'denoise', 'retouch']) {
      final d = docs[name]!;
      SourcePixels.attach(shown, null);
      final before = CanonicalSource(shown, info);
      expect(before.pixels, isNull);
      final idBefore = before.identity;
      // Without pixels: the whole image on the level of the small image (LOD 2), and LOD 0 tiles
      // enlarged from it.
      final a = await ex.render(req(d, before, lod: 2));
      final aBytes = await _bytes(a.image);
      a.dispose();
      final upsampled = await tiles(ex, d, before, 0);

      SourcePixels.attach(shown, late);
      final after = CanonicalSource(shown, info);
      expect(after.pixels, isNotNull);
      expect(after.identity, idBefore, reason: '$name: pixels arrived, same identity');
      // On the level of the small image, documents without denoise are hits and nothing is computed
      // again. With denoise the result is now denoised at full size and downsampled, like a cold
      // render.
      final puts = cache.putsOf(CacheKind.finalTile);
      final b = await ex.render(req(d, after, lod: 2));
      final bBytes = await _bytes(b.image);
      b.dispose();
      final cold = await DocRenderExecutor(shaders).render(req(d, CanonicalSource(shown, info), lod: 2));
      expect(bBytes, await _bytes(cold.image), reason: '$name: LOD 2 matches the cold render');
      cold.dispose();
      if (name == 'denoise') {
        expect(cache.putsOf(CacheKind.finalTile), greaterThan(puts), reason: 'with denoise, the final preview has to denoise at full size');
      } else {
        expect(cache.putsOf(CacheKind.finalTile), puts, reason: '$name: results on the level of the small image are hits');
        expect(bBytes, aBytes);
      }
      // Finer levels are computed again from the pixels: they equal the cold render and not the
      // enlarged version.
      final fine = await tiles(ex, d, after, 0);
      final fineCold = await tiles(DocRenderExecutor(shaders), d, CanonicalSource(shown, info), 0);
      var differs = false;
      for (final id in fine.keys) {
        expect(fine[id], fineCold[id], reason: '$name: tile $id matches the cold render');
        if (!_equal(fine[id]!, upsampled[id]!)) differs = true;
      }
      expect(differs, isTrue, reason: '$name: LOD 0 should no longer be enlarged from the small image');
    }
  });

  test('preparing the next finer level: later renders upload no pixels and are bit-identical; skipped when not needed; can be cancelled', () async {
    // At output LOD 2 a document that needs resampling reads canonical level 1, finer than level 2
    // at hand.
    final d = docs['lens']!;
    final source = CanonicalSource(level2, info, pixels: pixels);
    var before = SourcePixels.debugUploadedPixels;
    final cold = await DocRenderExecutor(shaders).render(req(d, source, lod: 2));
    final ref = await _bytes(cold.image);
    cold.dispose();
    expect(SourcePixels.debugUploadedPixels, greaterThan(before), reason: 'at LOD 2 this document needs level 1 computed from full-size pixels');

    final cache = TileCache();
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache);
    final live = SourcePixels.debugLiveCount;
    // A cancel leaves nothing.
    await expectLater(ex.prewarmFinerLevel(source, isCancelled: () => true), throwsA(isA<DocRenderCancelled>()));
    expect(cache.countOf(CacheKind.sourceLevel), 0);

    expect(await ex.prewarmFinerLevel(source), isTrue);
    expect(cache.prioritiesOf(CacheKind.sourceLevel), [CachePriority.prefetch]);
    expect(await ex.prewarmFinerLevel(source), isFalse, reason: 'already there');
    expect(SourcePixels.debugLiveCount, live);

    before = SourcePixels.debugUploadedPixels;
    final warm = await ex.render(req(d, source, lod: 2));
    expect(await _bytes(warm.image), ref, reason: 'the prepared level matches one computed on demand');
    warm.dispose();
    expect(SourcePixels.debugUploadedPixels, before, reason: 'level 1 comes from the cache without another upload');
    expect(cache.prioritiesOf(CacheKind.sourceLevel), [CachePriority.normal], reason: 'was used');

    // Cases where it is not needed.
    expect(await DocRenderExecutor(shaders).prewarmFinerLevel(source), isFalse, reason: 'without a cache');
    final other = TileCache();
    addTearDown(other.clear);
    final ex2 = DocRenderExecutor(shaders, cache: other);
    expect(await ex2.prewarmFinerLevel(CanonicalSource(full, info)), isFalse, reason: 'standard photo: no full-size pixels');
    expect(await ex2.prewarmFinerLevel(CanonicalSource.fromPixels(pixels, info)), isFalse, reason: 'no small image');
    final level1 = await pyramidDown(shaders, full);
    expect(
      await ex2.prewarmFinerLevel(CanonicalSource(level1, info, pixels: pixels)),
      isFalse,
      reason: 'the small image is level 1: the next finer level is full size, uploaded by region and never as a whole',
    );
    level1.dispose();
    expect(other.length, 0);
  });

  test('levels between full size and the small image: uploads only the used block, or uses the whole level when it is cached', () async {
    const w = 2048, h = 1536;
    final big = await photoLikeSource(w, h, sensorNoise: 0.02);
    final px = SourcePixels.copyOf(await _bytes(big), w, h);
    final l1 = await pyramidDown(shaders, big);
    final l2 = await pyramidDown(shaders, l1);
    l1.dispose();
    addTearDown(() {
      big.dispose();
      l2.dispose();
      px.release();
    });
    final bigInfo = sourceOf(w, h);
    final d = sampleDocs(w, h)['develop']!;
    final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 1);
    final first = layer.tiles.first, last = layer.tiles.last;

    Future<Uint8List> tile(DocRenderExecutor ex, EditDocument doc, CanonicalSource s, TileId id) async {
      late Uint8List out;
      final images = <ui.Image>[];
      await ex.renderTiles(req(doc, s, lod: 1), [id], (_, img) => images.add(img));
      out = await _bytes(images.single);
      images.single.dispose();
      return out;
    }

    // Reference: the whole image at full size as the source.
    final whole = CanonicalSource(big, bigInfo);
    final refFirst = await tile(DocRenderExecutor(shaders), d, whole, first);
    final refLast = await tile(DocRenderExecutor(shaders), d, whole, last);

    final source = CanonicalSource(l2, bigInfo, pixels: px);
    final cache = TileCache();
    addTearDown(cache.clear);
    final ex = DocRenderExecutor(shaders, cache: cache);
    var before = SourcePixels.debugUploadedPixels;
    expect(await tile(ex, d, source, first), refFirst);
    final uploaded = SourcePixels.debugUploadedPixels - before;
    expect(uploaded, greaterThan(0));
    expect(uploaded, lessThanOrEqualTo(1024 * 1024), reason: 'a block of level 1 aligned to 512 ↔ 1024×1024 at full size, not the whole image');
    // The same block with other parameters: from the cache, without another upload.
    final graded = d.copyWith(develop: d.develop.copyWith(exposure: d.develop.exposure + 0.3));
    before = SourcePixels.debugUploadedPixels;
    (await tile(ex, graded, source, first)).length;
    expect(SourcePixels.debugUploadedPixels - before, 0);

    // With the whole level prepared, tiles elsewhere use it without another upload.
    expect(await ex.prewarmFinerLevel(source), isTrue);
    before = SourcePixels.debugUploadedPixels;
    expect(await tile(ex, d, source, last), refLast);
    expect(SourcePixels.debugUploadedPixels - before, 0, reason: 'the whole level is cached');
  });

  test('spot heal search (canonical layer that is not a pyramid level) uploads only the used block, and what it reads back matches drawing the whole layer; a search on another level takes full size from the cache', () async {
    const w = 2600, h = 1800;
    final big = await photoLikeSource(w, h, sensorNoise: 0.02);
    final px = SourcePixels.copyOf(await _bytes(big), w, h);
    big.dispose();
    final l2 = await pyramidLevelFromPixels(shaders, px, 2);
    addTearDown(() {
      DocRenderExecutor.debugSpotInput = null;
      DocRenderExecutor.debugSpotWholeLayer = null;
      l2.dispose();
      px.release();
    });
    final source = CanonicalSource(l2, sourceOf(w, h), pixels: px);
    Future<(int, Uint8List)> search(TileCache cache, double radius, {bool whole = false}) async {
      final spot = RetouchStroke(
        stroke: strokeOf('s', const [Vec2(2080, 1450)], radius: radius, hardness: 0.6),
        toolId: 'spotHeal',
        toolVersion: 1,
        data: SpotHealData.pending,
      );
      final doc = EditDocument(
        source: sourceOf(w, h),
        retouch: RetouchStack(layers: [RetouchLayer(id: const NodeId('r_main'), strokes: [spot])]),
      );
      late Uint8List got;
      DocRenderExecutor.debugSpotInput = (rgba, frame, window) => got = Uint8List.fromList(rgba);
      DocRenderExecutor.debugSpotWholeLayer = whole;
      final before = SourcePixels.debugUploadedPixels;
      expect(await DocRenderExecutor(shaders, cache: cache).searchSpotHeal(doc, spot.id, source), isNotNull);
      return (SourcePixels.debugUploadedPixels - before, got);
    }

    // Radius 12 scales from full size, radius 20 from level 1.
    for (final (radius, near) in const [(12.0, 11.5), (20.0, 19.5)]) {
      final cache = TileCache(), cold = TileCache();
      final (uploaded, got) = await search(cache, radius);
      expect(uploaded, inExclusiveRange(0, w * h * 2 ~/ 3), reason: 'radius $radius');
      final (all, want) = await search(cold, radius, whole: true);
      expect(all, greaterThanOrEqualTo(w * h));
      expect(_equal(got, want), isTrue, reason: 'radius $radius: what is read back matches the whole layer');
      expect((await search(cache, near)).$1, 0, reason: 'radius $near');
      cache.clear();
      cold.clear();
    }
  });
}
