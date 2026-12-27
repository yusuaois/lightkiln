// On a canonical layer coarser than full size, denoise = denoise at full size, then downsample 2×2
// level by level. Also runs on devices (seam group of the device suite).
// - The base of level m matches full-size denoise and repeated halving bit for bit, for m = 1 / 2 /
//   3, for a whole image and for pixels in memory as the source, with small blocks so that a level
//   spans many of them.
// - A transient render denoises on the level itself, whatever the cache holds.
// - Full-size denoise runs once: rendering again, changing develop parameters and tiles of the same
//   level do not repeat it, changing denoise parameters does. After a cancellation the next render
//   continues from the finished blocks.
// - Tiles match the whole image (denoise + retouch + geometry), with and without a cache.
// - LODs agree better: on a noisy image, LOD 1 / 2 is closer to "render at full size, then
//   downsample" than denoising on the level itself.
// - Coarser levels do not repeat full-size denoise when the cache holds a finer level of the same
//   denoise (histogram and color picker after the whole-image preview). They match the cold render
//   bit for bit. Transient renders and other denoise parameters do not borrow.
// - Random sequences (level, whole image / tiles, two sources, two sets of denoise parameters,
//   cancellation, transient): every step matches the cold render bit for bit.
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/source_pixels.dart';
import 'package:lightkiln/render/source_pyramid.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

// Odd sides: the last column or row of a level covers only one texel.
const int kW = 771, kH = 509;

Future<Uint8List> _bytes(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// Size of level [m].
TileRect _level(int w, int h, int m) =>
    TileRect(0, 0, (w + (1 << m) - 1) >> m, (h + (1 << m) - 1) >> m);

void main() {
  late ShaderRegistry shaders;
  late ui.Image full;
  late SourcePixels pixels;
  final info = sourceOf(kW, kH);

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    full = await photoLikeSource(kW, kH, sensorNoise: 0.04);
    pixels = await sourcePixelsOf(full);
  });
  tearDownAll(() {
    full.dispose();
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
      DocRenderExecutor.debugDenoiseFromFull = true;
    });
  });

  final docs = sampleDocs(kW, kH);
  EditDocument denoised({double luma = 60, double color = 40}) =>
      docs['neutral']!.copyWith(develop: DevelopParams(denoiseLuma: luma, denoiseColor: color));

  CanonicalSource whole() => CanonicalSource(full, info);
  CanonicalSource tiled() => CanonicalSource.fromPixels(pixels, info);

  /// Content of level [m] of the canonical layer (source → denoise → retouch layers).
  Future<ui.Image> canon(
    DocRenderExecutor ex,
    EditDocument d,
    CanonicalSource s,
    int m, {
    bool transient = false,
  }) async {
    final r = await ex.render(
      DocRenderRequest(
        document: d,
        purpose: DocPurpose.historySnapshot,
        source: s,
        canonicalFrame: DocRenderExecutor.levelFrame(info, m),
        transient: transient,
      ),
    );
    return r.image;
  }

  DocRenderRequest view(EditDocument d, CanonicalSource s, int lod, {bool transient = false}) =>
      DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: s, outputLod: lod, transient: transient);

  test('the base of level m matches full-size denoise and repeated halving, bit for bit', () async {
    final d = denoised();
    // Reference: the canonical layer at full size (denoised there), halved by hand level by level.
    var ref = await canon(DocRenderExecutor(shaders), d, whole(), 0);
    for (var m = 1; m <= 3; m++) {
      final next = await pyramidDown(shaders, ref, layer: _level(kW, kH, m - 1));
      ref.dispose();
      ref = next;
      final want = await _bytes(ref);
      for (final (label, s) in [('whole image', whole()), ('pixels', tiled())]) {
        for (final block in [64, 256, 2048]) {
          DocRenderExecutor.debugSourceBlock = block;
          final got = await canon(DocRenderExecutor(shaders), d, s, m);
          expect((got.width, got.height), (ref.width, ref.height));
          expect(await _bytes(got), want, reason: 'm = $m, $label, block $block');
          got.dispose();
        }
      }
    }
    ref.dispose();
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('transient denoises on the level itself, whatever the cache holds', () async {
    final d = denoised();
    for (final m in [1, 2]) {
      // Denoise on the level itself.
      DocRenderExecutor.debugDenoiseFromFull = false;
      final old = await canon(DocRenderExecutor(shaders), d, whole(), m);
      final oldBytes = await _bytes(old);
      old.dispose();
      DocRenderExecutor.debugDenoiseFromFull = true;

      final cache = TileCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      final t0 = await canon(ex, d, whole(), m, transient: true);
      expect(await _bytes(t0), oldBytes, reason: 'm = $m: cold transient render');
      t0.dispose();
      final fin = await canon(ex, d, whole(), m);
      final finBytes = await _bytes(fin);
      expect(finBytes, isNot(oldBytes), reason: 'the two ways give different pixels');
      fin.dispose();
      // With the final result in the cache, a transient render still goes its own way.
      final t1 = await canon(ex, d, whole(), m, transient: true);
      expect(await _bytes(t1), oldBytes, reason: 'm = $m: with the final result in the cache');
      t1.dispose();
      final fin2 = await canon(ex, d, whole(), m);
      expect(await _bytes(fin2), finBytes);
      fin2.dispose();
      cache.clear();
    }
    // When the canonical layer has full size there is no difference.
    final a = await canon(DocRenderExecutor(shaders), d, whole(), 0);
    final b = await canon(DocRenderExecutor(shaders), d, whole(), 0, transient: true);
    expect(await _bytes(a), await _bytes(b));
    a.dispose();
    b.dispose();
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('full-size denoise runs once, again only for new denoise parameters, and continues from finished blocks after a cancellation', () async {
    final d = denoised();
    final cache = TileCache();
    final ex = DocRenderExecutor(shaders, cache: cache);
    addTearDown(cache.clear);
    const lod = 1;
    final blocks = ((kW + 255) ~/ 256) * ((kH + 255) ~/ 256);

    Future<int> run(Future<void> Function() body) async {
      final before = ex.debugFullDenoiseBlocks;
      await body();
      return ex.debugFullDenoiseBlocks - before;
    }

    expect(await run(() async => (await ex.render(view(d, whole(), lod))).dispose()), blocks, reason: 'first time: once per block');
    expect(await run(() async => (await ex.render(view(d, whole(), lod))).dispose()), 0, reason: 'render again');
    final graded = d.copyWith(develop: d.develop.copyWith(exposure: 0.4));
    expect(await run(() async => (await ex.render(view(graded, whole(), lod))).dispose()), 0, reason: 'change develop parameters');
    // Tiles of the same level. The geometry does not interpolate, so they also read level 1 of the
    // canonical layer.
    final layer = DocRenderExecutor.outputLayer(graded, DocPurpose.viewport, lod);
    expect(
      await run(() => ex.renderTiles(view(graded, whole(), lod), layer.tiles, (_, img) => img.dispose())),
      0,
      reason: 'tiles of the same level use the base left by the whole-image render',
    );
    // New denoise parameters: compute again.
    final stronger = d.copyWith(develop: d.develop.copyWith(denoiseLuma: 80));
    expect(await run(() async => (await ex.render(view(stronger, whole(), lod))).dispose()), blocks);

    // Cancel midway: finished blocks stay and the next render computes only the rest.
    final other = d.copyWith(develop: d.develop.copyWith(denoiseLuma: 35));
    final start = ex.debugFullDenoiseBlocks;
    final partial = await run(() async {
      try {
        final r = await ex.render(
          DocRenderRequest(
            document: other,
            purpose: DocPurpose.viewport,
            source: whole(),
            outputLod: lod,
            isCancelled: () => ex.debugFullDenoiseBlocks - start >= 3,
          ),
        );
        r.dispose();
        fail('should have been cancelled');
      } on DocRenderCancelled {
        // expected
      }
    });
    expect(partial, inExclusiveRange(0, blocks));
    final rest = await run(() async => (await ex.render(view(other, whole(), lod))).dispose());
    expect(partial + rest, blocks, reason: 'the $partial blocks finished before the cancellation are not computed again');
    // Same result as without the interruption.
    final a = await ex.render(view(other, whole(), lod));
    final b = await DocRenderExecutor(shaders).render(view(other, whole(), lod));
    expect(await _bytes(a.image), await _bytes(b.image));
    a.dispose();
    b.dispose();
    expect(ex.debugRunsOf(DocNodeKind.denoise), greaterThan(0));
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('tiles match the whole image (denoise + retouch + geometry), with and without a cache', () async {
    const noise = DevelopParams(denoiseLuma: 55, denoiseColor: 50);
    final cases = {
      'everything': docs['everything']!,
      'retouch + denoise': docs['retouch']!.copyWith(develop: noise),
      'lens + denoise': docs['lens']!.copyWith(develop: noise),
      'crop + denoise': docs['crop']!.copyWith(develop: noise),
    };
    for (final e in cases.entries) {
      for (final lod in [1, 2]) {
        final d = e.value;
        final ref = await DocRenderExecutor(shaders).render(view(d, whole(), lod));
        final refBytes = await _bytes(ref.image);
        final rw = ref.image.width;
        ref.dispose();
        final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, lod);
        for (final (label, s) in [('whole image', whole()), ('pixels', tiled())]) {
          for (final cached in [false, true]) {
            final cache = cached ? TileCache() : null;
            final ex = DocRenderExecutor(shaders, cache: cache);
            // One tile at a time, each needing another canonical region, then all together.
            for (final batch in [
              for (final id in layer.tiles) [id],
              layer.tiles.toList(),
            ]) {
              final images = <TileId, ui.Image>{};
              await ex.renderTiles(view(d, s, lod), batch, (id, img) => images[id] = img);
              for (final t in images.entries) {
                final r = layer.rectOf(t.key);
                final tb = await _bytes(t.value);
                for (var y = 0; y < r.height; y++) {
                  final a = ((r.top + y) * rw + r.left) * 4, b = y * r.width * 4;
                  expect(
                    tb.sublist(b, b + r.width * 4),
                    refBytes.sublist(a, a + r.width * 4),
                    reason: '${e.key} LOD $lod $label, cache $cached: ${t.key} row $y',
                  );
                }
                t.value.dispose();
              }
            }
            cache?.clear();
          }
        }
      }
    }
  }, timeout: const Timeout(Duration(minutes: 15)));

  test('a coarser level is halved from a finer level of the same denoise in the cache, without full-size denoise, and matches the cold render', () async {
    final d = denoised();
    final blocks = ((kW + 255) ~/ 256) * ((kH + 255) ~/ 256);
    for (final (label, s) in [('whole image', whole()), ('pixels', tiled())]) {
      final cache = TileCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      Future<(int, Uint8List)> run(DocRenderRequest req) async {
        final before = ex.debugFullDenoiseBlocks;
        final r = await ex.render(req);
        final bytes = await _bytes(r.image);
        r.dispose();
        return (ex.debugFullDenoiseBlocks - before, bytes);
      }

      Future<Uint8List> cold(DocRenderRequest req) async {
        final r = await DocRenderExecutor(shaders).render(req);
        final bytes = await _bytes(r.image);
        r.dispose();
        return bytes;
      }

      // Level 1, the one of the whole-image preview: full-size denoise once per block.
      expect((await run(view(d, s, 1))).$1, blocks, reason: label);
      // A coarser level as used by the histogram and color picker (level 3, two levels away): level
      // 1 halved twice.
      final l3 = await run(view(d, s, 3));
      expect(l3.$1, 0, reason: '$label: level 3 must not run full-size denoise again');
      expect(l3.$2, await cold(view(d, s, 3)), reason: '$label: level 3 matches the cold render');
      // The level in between (level 2): the nearest finer level is level 1.
      final l2 = await run(view(d, s, 2));
      expect(l2.$1, 0, reason: '$label: level 2');
      expect(l2.$2, await cold(view(d, s, 2)), reason: '$label: level 2 matches the cold render');
      // Tiles of level 2 with other develop parameters, so that the final results are not cached.
      final graded = d.copyWith(develop: d.develop.copyWith(exposure: 0.3));
      final layer = DocRenderExecutor.outputLayer(graded, DocPurpose.viewport, 2);
      final before = ex.debugFullDenoiseBlocks;
      final got = <TileId, Uint8List>{}, want = <TileId, Uint8List>{};
      final images = <TileId, ui.Image>{};
      await ex.renderTiles(view(graded, s, 2), layer.tiles, (id, img) => images[id] = img);
      for (final t in images.entries) {
        got[t.key] = await _bytes(t.value);
        t.value.dispose();
      }
      images.clear();
      await DocRenderExecutor(shaders).renderTiles(view(graded, s, 2), layer.tiles, (id, img) => images[id] = img);
      for (final t in images.entries) {
        want[t.key] = await _bytes(t.value);
        t.value.dispose();
      }
      expect(ex.debugFullDenoiseBlocks - before, 0, reason: '$label: tiles of level 2');
      expect(got.keys.toSet(), want.keys.toSet());
      for (final id in want.keys) {
        expect(got[id], want[id], reason: '$label: tile $id matches the cold render');
      }
      // Other denoise parameters are part of the key and do not borrow.
      final other = denoised(luma: 35);
      final o3 = await run(view(other, s, 3));
      expect(o3.$1, blocks, reason: '$label: other denoise parameters compute again');
      expect(o3.$2, await cold(view(other, s, 3)));
      // A transient render denoises on the level itself and gets other pixels: it does not borrow,
      // and leaves nothing a final render would borrow.
      final t2 = await run(view(other, s, 2, transient: true));
      expect(t2.$1, 0);
      expect(t2.$2, await cold(view(other, s, 2, transient: true)), reason: '$label: transient matches the cold render');
      cache.clear();
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('random sequences of level / whole image / tiles / source / denoise parameters / cancellation / transient: every step matches the cold render', () async {
    var derived = 0;
    for (final seed in [11, 12, 13]) {
      final rnd = math.Random(seed);
      final cache = TileCache();
      final ex = DocRenderExecutor(shaders, cache: cache);
      for (var step = 0; step < 16; step++) {
        final d = denoised(luma: const [35.0, 60.0][rnd.nextInt(2)]);
        final doc = d.copyWith(develop: d.develop.copyWith(exposure: rnd.nextInt(3) * 0.2));
        final s = rnd.nextBool() ? whole() : tiled();
        final lod = 1 + rnd.nextInt(3);
        final transient = rnd.nextInt(5) == 0;
        final req = view(doc, s, lod, transient: transient);
        final what = 'seed $seed step $step (LOD $lod, denoise ${doc.develop.denoiseLuma}, ${transient ? 'transient' : 'final'})';
        switch (rnd.nextInt(3)) {
          case 0:
            final a = await ex.render(req);
            final b = await DocRenderExecutor(shaders).render(req);
            expect(await _bytes(a.image), await _bytes(b.image), reason: '$what whole image');
            a.dispose();
            b.dispose();
          case 1:
            final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, lod);
            final ids = [
              for (final id in layer.tiles)
                if (rnd.nextBool()) id,
            ];
            if (ids.isEmpty) ids.add(layer.tiles.first);
            final got = <TileId, ui.Image>{}, want = <TileId, ui.Image>{};
            await ex.renderTiles(req, ids, (id, img) => got[id] = img);
            await DocRenderExecutor(shaders).renderTiles(req, ids, (id, img) => want[id] = img);
            expect(got.keys.toSet(), want.keys.toSet(), reason: what);
            for (final id in want.keys) {
              expect(await _bytes(got[id]!), await _bytes(want[id]!), reason: '$what tile $id');
              got[id]!.dispose();
              want[id]!.dispose();
            }
          default:
            // Cancel after a few blocks: the partial level is continued or borrowed by later
            // renders.
            final start = ex.debugFullDenoiseBlocks;
            final stopAt = 1 + rnd.nextInt(4);
            try {
              final r = await ex.render(
                DocRenderRequest(
                  document: doc,
                  purpose: DocPurpose.viewport,
                  source: s,
                  outputLod: lod,
                  transient: transient,
                  isCancelled: () => ex.debugFullDenoiseBlocks - start >= stopAt,
                ),
              );
              final b = await DocRenderExecutor(shaders).render(req);
              expect(await _bytes(r.image), await _bytes(b.image), reason: '$what was not cancelled');
              r.dispose();
              b.dispose();
            } on DocRenderCancelled {
              // expected
            }
        }
      }
      derived += ex.debugFinerDenoiseBlocks;
      cache.clear();
    }
    expect(derived, greaterThan(0), reason: 'the sequences should contain blocks halved from a finer level');
  }, timeout: const Timeout(Duration(minutes: 15)));

  test('LODs agree better: closer to rendering at full size and downsampling than denoise on the level itself', () async {
    // Sides that are multiples of 4 map output pixels one to one to canonical pixels. With odd
    // sides the output layer is resampled, which would hide the difference.
    const w = 768, h = 512;
    final src = await photoLikeSource(w, h, sensorNoise: 0.04);
    addTearDown(src.dispose);
    final evenInfo = sourceOf(w, h);
    final d = sampleDocs(w, h)['neutral']!.copyWith(develop: const DevelopParams(denoiseLuma: 70));
    CanonicalSource whole() => CanonicalSource(src, evenInfo);
    var ref = (await DocRenderExecutor(shaders).render(view(d, whole(), 0))).image;
    for (final lod in [1, 2]) {
      final next = await pyramidDown(shaders, ref, layer: _level(w, h, lod - 1));
      ref.dispose();
      ref = next;
      final want = await _bytes(ref);
      Future<double> meanAbs() async {
        final r = await DocRenderExecutor(shaders).render(view(d, whole(), lod));
        final got = await _bytes(r.image);
        r.dispose();
        expect(got.length, want.length);
        var sum = 0;
        for (var i = 0; i < got.length; i++) {
          sum += (got[i] - want[i]).abs();
        }
        return sum / got.length;
      }

      DocRenderExecutor.debugDenoiseFromFull = false;
      final before = await meanAbs();
      DocRenderExecutor.debugDenoiseFromFull = true;
      final after = await meanAbs();
      // ignore: avoid_print
      print('LOD $lod: mean difference from rendering at full size and downsampling: denoise on the level ${before.toStringAsFixed(3)} levels → downsampled from full size ${after.toStringAsFixed(3)} levels');
      expect(after, lessThan(before * 0.5), reason: 'LOD $lod');
      expect(after, lessThan(0.6), reason: 'LOD $lod: only the rounding of develop and other nodes on the two levels remains');
    }
    ref.dispose();
  }, timeout: const Timeout(Duration(minutes: 5)));
}
