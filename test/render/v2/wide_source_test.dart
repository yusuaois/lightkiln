// Wide-range photos (`core/wide.frag`, a linear DNG with content above white) from pixels to
// picture:
//
// - Reducing a wide image to 8 bits rounds [0, 1], and everything brighter than white is white.
// - A photo without anything brighter than white gives the same picture as a wide image, except for
//   rounding, after geometry, denoise, retouch and sharpen.
// - Content above white stays. A wide image 3 EV brighter equals the original after exposure −3, a
//   local −2 EV recovers a global +2 EV, highlights −100 shows detail up to 16 times white, and
//   history restore and retouch carry content above white.
// - Rendering the whole layer, rendering by tiles, and holding only a reduced level like the
//   preview are bit-identical.
// - The live picture while painting matches the cold render after the commit.
// - A wide-range photo whose pixels are gone gives no picture, instead of rendering its 8-bit
//   image.
// - The pixels decide whether a photo is wide-range, not the decoder in the edit record.
// - When the whole layer does not fit in a texture, tiles drawn in batches and the live picture are
//   bit-identical to one that fits.
//
// Other render tests can also run on wide-range photos, with the environment variable `LIGHTKILN_WIDE`
// (see `doc_v2_samples.dart`).
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/render/gpu_limits.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/graph/v2/passes.dart';
import 'package:lightkiln/render/source_pixels.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/live_strokes.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/viewport_harness.dart' show LiveImages;
import '../../helpers/wide_samples.dart';

const int kW = 384, kH = 256;
const _all = ui.Rect.fromLTWH(0, 0, kW * 1.0, kH * 1.0);

double _decode(double v) => v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
double _encode(double x) => x <= 0.0031308 ? x * 12.92 : 1.055 * math.pow(x, 1 / 2.4) - 0.055;

void main() {
  late ShaderRegistry shaders;
  late ui.Image image;
  late Uint8List photo;
  late CanonicalSource plain;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(kW, kH, sensorNoise: 4);
    photo = await bytesOf(image);
    plain = CanonicalSource(image, sourceOf(kW, kH));
  });
  tearDownAll(() => image.dispose());

  /// A wide image with every pixel of [photo] brighter by [ev] stops in linear light.
  Uint8List brighter(double ev) => wideBytes(kW, kH, (x, y) {
    final i = (y * kW + x) * 4;
    double at(int c) => _encode(_decode(photo[i + c] / 255) * math.pow(2, ev));
    return (at(0), at(1), at(2));
  });

  Future<Uint8List> render(
    EditDocument doc,
    CanonicalSource source, {
    DocPurpose purpose = DocPurpose.export,
    int? lod,
  }) async {
    final r = await DocRenderExecutor(
      shaders,
    ).render(DocRenderRequest(document: doc, purpose: purpose, source: source, outputLod: lod));
    final out = await bytesOf(r.image);
    r.dispose();
    return out;
  }

  int worst(Uint8List a, Uint8List b) {
    expect(a.length, b.length);
    var most = 0;
    for (var i = 0; i < a.length; i++) {
      most = math.max(most, (a[i] - b[i]).abs());
    }
    return most;
  }

  EditDocument wideDoc({
    DevelopParams develop = DevelopParams.neutral,
    RetouchStack retouch = RetouchStack.empty,
    List<LocalAdjustment> locals = const [],
    Map<NodeId, Snapshot> snapshots = const {},
  }) => EditDocument(
    source: wideSourceOf(kW, kH),
    develop: develop,
    retouch: retouch,
    locals: locals,
    snapshots: snapshots,
  );

  /// A brush that covers the whole photo.
  BrushComponent everywhere(String id) => BrushComponent(
    id: NodeId(id),
    strokes: [
      strokeOf('s_$id', const [Vec2(0, kH / 2), Vec2(kW * 1.0, kH / 2)], radius: 400, hardness: 1),
    ],
  );

  test('reducing to 8 bits: rounds, everything brighter than white is white', () async {
    await shaders.loadWide();
    double value(int x, int y, int c) => (y * 64 + x + c * 7) * kWideTop / (64 * 32 + 14);
    final pixels = SourcePixels.copyOf(
      wideBytes(64, 32, (x, y) => (value(x, y, 0), value(x, y, 1), value(x, y, 2))),
      64,
      32,
      wide: true,
    );
    final wide = await pixels.upload(const TileRect(0, 0, 64, 32));
    final out = await bytesOf(await narrowImage(shaders, wide));
    for (var i = 0; i < 64 * 32; i++) {
      for (var c = 0; c < 3; c++) {
        final v = (value(i % 64, i ~/ 64, c) * 65535 / kWideTop).round() * kWideTop / 65535;
        expect(out[i * 4 + c], closeTo(v.clamp(0.0, 1.0) * 255, 0.501), reason: '$i $c');
      }
      expect(out[i * 4 + 3], 255);
    }
    wide.dispose();
    pixels.release();
  });

  test('nothing brighter than white: geometry, denoise, retouch and sharpen differ from a standard photo only by rounding', () async {
    final docs = sampleDocs(kW, kH);
    final wide = wideSource(widened(photo, kW, kH), kW, kH);
    for (final name in ['neutral', 'lens', 'perspective', 'crop', 'retouch', 'denoise', 'sharpen']) {
      for (final (purpose, lod) in [(DocPurpose.export, null), (DocPurpose.viewport, 1)]) {
        final a = await render(docs[name]!, plain, purpose: purpose, lod: lod);
        final b = await render(onWide(docs[name]!), wide, purpose: purpose, lod: lod);
        expect(
          worst(a, b),
          lessThanOrEqualTo(name == 'neutral' && lod == null ? 0 : 3),
          reason: '$name ${purpose.name}',
        );
      }
    }
    wide.pixels!.release();
  });

  test('the guides of subject and smart select are 8-bit and match those of a standard photo', () async {
    final doc = sampleDocs(kW, kH)['retouch']!;
    final wide = wideSource(widened(photo, kW, kH), kW, kH);
    for (final purpose in [DocPurpose.samGuide, DocPurpose.smartRegionGuide]) {
      final a = await render(doc, plain, purpose: purpose);
      final b = await render(onWide(doc), wide, purpose: purpose);
      expect(worst(a, b), lessThanOrEqualTo(3), reason: purpose.name);
    }
    wide.pixels!.release();
  });

  group('content above white', () {
    test('3 EV brighter with exposure −3 equals the original', () async {
      final wide = wideSource(brighter(3), kW, kH);
      final back = await render(wideDoc(develop: const DevelopParams(exposure: -3)), wide);
      expect(worst(back, photo), lessThanOrEqualTo(1));
      wide.pixels!.release();
    });

    test('local −2 EV recovers global +2 EV', () async {
      final wide = wideSource(widened(photo, kW, kH), kW, kH);
      final locals = [
        localOf('l', [everywhere('c')], {'exposure': -2}),
      ];
      final back = await render(wideDoc(develop: const DevelopParams(exposure: 2), locals: locals), wide);
      expect(worst(back, photo), lessThanOrEqualTo(1));
      wide.pixels!.release();
    });

    test('highlights −100: detail is visible up to 16 times white', () async {
      // From white to 16 times white from left to right, even in stops.
      final ramp = wideSource(
        wideBytes(kW, kH, (x, y) {
          final v = _encode(math.pow(2, 4 * x / (kW - 1)).toDouble());
          return (v, v, v);
        }),
        kW,
        kH,
      );
      final flat = await render(wideDoc(), ramp);
      expect(flat.every((v) => v == 255), isTrue, reason: 'all white without it');
      final out = await render(wideDoc(develop: const DevelopParams(highlights: -100)), ramp);
      int at(int x) => out[x * 4 + 1];
      expect(at(0), lessThan(200));
      expect(at(kW - 1), inInclusiveRange(253, 255));
      for (var x = 32; x < kW; x += 32) {
        expect(at(x), greaterThan(at(x - 32)), reason: 'x = $x');
      }
      ramp.pixels!.release();
    });

    test('clone, heal and history restore carry content above white', () async {
      // The left half is 8 times white, the right half middle gray.
      final halves = wideSource(
        wideBytes(kW, kH, (x, y) {
          final v = x < kW ~/ 2 ? _encode(8) : 0.5;
          return (v, v, v);
        }),
        kW,
        kH,
      );
      const develop = DevelopParams(exposure: -4);
      final look = await render(wideDoc(develop: develop), halves);
      int at(Uint8List px, int x, int y) => px[(y * kW + x) * 4];
      final bright = at(look, 60, 60), dark = at(look, 330, 60);
      expect(bright, inInclusiveRange(150, 220));

      RetouchStroke stroke(String tool, Vec2 at, ToolData data, {double opacity = 1}) => RetouchStroke(
        stroke: strokeOf('s_$tool', [at], radius: 30, hardness: 0.9, opacity: opacity),
        toolId: tool,
        toolVersion: 1,
        data: data,
      );
      EditDocument withStroke(RetouchStroke s, {double layer = 1}) => wideDoc(
        develop: develop,
        retouch: RetouchStack(
          layers: [
            RetouchLayer(id: const NodeId('r'), opacity: layer, strokes: [s]),
          ],
        ),
        snapshots: {const NodeId('h'): HistorySnapshot(label: '', at: DateTime.utc(2026), fromRevision: 1)},
      );

      const right = Vec2(300, 128), fromLeft = OffsetToolData(Vec2(-200, 0));
      final cloned = await render(withStroke(stroke('clone', right, fromLeft)), halves);
      expect(at(cloned, 300, 128), bright);
      expect(at(cloned, 330, 60), dark);

      // Half opacity gives the midpoint of the encoded values; the bright side is not clipped to
      // white first.
      final half = _encode(_decode((_encode(8) + 0.5) / 2) * math.pow(2, -4)) * 255;
      final faint = await render(withStroke(stroke('clone', right, fromLeft), layer: 0.5), halves);
      expect(at(faint, 300, 128), closeTo(half, 1.5));

      // Heal: both sides are flat, so the result is the target side.
      final healed = await render(
        withStroke(stroke('heal', const Vec2(80, 128), const OffsetToolData(Vec2(0, 70)))),
        halves,
      );
      expect(at(healed, 80, 128), closeTo(bright, 1));

      // Clone first, then restore the state without the clone with the history brush.
      final undone = withStroke(stroke('clone', right, fromLeft)).appendRetouchStroke(
        stroke('history', right, const HistoryToolData(snapshotId: NodeId('h'))),
        newLayerId: const NodeId('r2'),
      );
      expect(at(await render(undone, halves), 300, 128), closeTo(dark, 1));

      // Restore a state with reduced exposure: the current 0 EV is all white, and the covered part
      // shows the snapshot picture.
      final restored = await render(
        wideDoc(
          locals: [
            LocalAdjustment(
              id: const NodeId('l'),
              components: [everywhere('c')],
              effect: const HistoryRestoreEffect(NodeId('h2')),
            ),
          ],
          snapshots: {
            const NodeId('h2'): HistorySnapshot(label: '', at: DateTime.utc(2026), fromRevision: 1, develop: develop),
          },
        ),
        halves,
      );
      expect(at(restored, 60, 60), closeTo(bright, 1));
      expect(at(restored, 330, 60), closeTo(dark, 1));
      halves.pixels!.release();
    });
  });

  for (final name in ['develop', 'everything', 'refine', 'denoise', 'grain', 'restore', 'nested']) {
    test('$name: whole layer, by tiles and holding only a reduced level are bit-identical', () async {
      final bytes = widened(photo, kW, kH, gain: 1.7);
      final doc = onWide({...sampleDocs(kW, kH), ...historyRestoreDocs(kW, kH)}[name]!);
      final wide = wideSource(bytes, kW, kH);
      for (final lod in [0, 1]) {
        final layer = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, lod).bounds;
        final whole = await render(doc, wide, purpose: DocPurpose.viewport, lod: lod);
        const edge = 100;
        final blocks = [
          for (var y = 0; y < layer.height; y += edge)
            for (var x = 0; x < layer.width; x += edge)
              TileRect(x, y, math.min(x + edge, layer.width), math.min(y + edge, layer.height)),
        ];
        final joined = Uint8List(whole.length);
        await DocRenderExecutor(shaders).renderRegions(
          DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: wide, outputLod: lod),
          [blocks],
          (rect, img) async {
            final px = await bytesOf(img);
            for (var y = 0; y < rect.height; y++) {
              joined.setRange(
                ((rect.top + y) * layer.width + rect.left) * 4,
                ((rect.top + y) * layer.width + rect.right) * 4,
                px,
                y * rect.width * 4,
              );
            }
          },
        );
        expect(listEquals(joined, whole), isTrue, reason: 'L$lod, by tiles');

        // Preview: holds a level of half the size, with the full-size pixels attached.
        final shown = await wideShown(shaders, bytes, kW, kH, level: 1);
        expect(
          listEquals(
            await render(doc, CanonicalSource(shown, doc.source), purpose: DocPurpose.viewport, lod: lod),
            whole,
          ),
          isTrue,
          reason: 'L$lod, holding a reduced level',
        );
        SourcePixels.of(shown)!.release();
        shown.dispose();
      }
      wide.pixels!.release();
    });
  }

  group('the live picture while painting matches the cold render after the commit', () {
    for (final (name, place) in [
      ('local brush', placeInto(const NodeId('l_brush'), const NodeId('c_brush'))),
      ('clone', placeClone(const Vec2(90, -40))),
      ('heal', placeHeal(const Vec2(90, -40))),
      ('history brush', placeHistory(const NodeId('h_before'))),
    ]) {
      test(name, () async {
        LiveSession.debugWaitForCoverage = true;
        addTearDown(() => LiveSession.debugWaitForCoverage = false);
        final base = onWide(sampleDocs(kW, kH)['everything']!);
        final wide = wideSource(widened(photo, kW, kH, gain: 1.7), kW, kH);
        DocRenderRequest req(EditDocument d) =>
            DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: wide, outputLod: 0);
        await render(base, wide, purpose: DocPurpose.viewport, lod: 0);
        final live = LiveImages();
        final ex = DocRenderExecutor(
          shaders,
          cache: TileCache(budgetBytes: 256 << 20, availableMemory: () => null),
        );
        final before = await ex.render(req(base));
        final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 0).bounds;
        final session = await ex.beginLive(
          req(base),
          apply: place.apply,
          targets: [LiveTarget(layer, image: before.image)],
        );
        final stroke = walkStroke(
          5,
          const Vec2(kW / 2, kH / 2),
          points: 40,
          radius: 14,
          opacity: 0.8,
          within: _all.deflate(30),
        );
        ui.Image? shown;
        for (var n = 4; n <= 40; n += 4) {
          final o = await session.update(strokePrefix(stroke, n));
          if (o?.images[layer] case final img?) {
            shown?.dispose();
            shown = img.clone();
          }
          o?.dispose();
        }
        final want = await render(
          place.apply(base, strokeCommitted(stroke)),
          wide,
          purpose: DocPurpose.viewport,
          lod: 0,
        );
        expect(listEquals(await bytesOf(shown!), want), isTrue, reason: 'last frame');
        final promo = await session.commit(strokeCommitted(stroke));
        await promo.coverageStored;
        promo.dispose();
        final after = await ex.render(req(place.apply(base, strokeCommitted(stroke))));
        expect(listEquals(await bytesOf(after.image), want), isTrue, reason: 'after the commit');
        shown.dispose();
        before.dispose();
        after.dispose();
        ex.cache!.clear();
        await live.settle();
        expect(live.count, 0, reason: live.describe());
        live.stop();
        wide.pixels!.release();
      });
    }
  });

  test('no picture when the pixels are gone', () async {
    final shown = await wideShown(shaders, widened(photo, kW, kH), kW, kH);
    SourcePixels.of(shown)!.release();
    expect(render(wideDoc(), CanonicalSource(shown, wideSourceOf(kW, kH))), throwsA(isA<DocRenderCancelled>()));
    shown.dispose();
  });

  group('another decoder in the edit record', () {
    final docs = sampleDocs(kW, kH);

    for (final level in [0, 1]) {
      test('wide-range photo, holding level $level', () async {
        final shown = await wideShown(shaders, widened(photo, kW, kH, gain: 1.7), kW, kH, level: level);
        final want = onWide(docs['everything']!);
        final recorded = docs['everything']!;
        for (final lod in [0, 1]) {
          expect(
            listEquals(
              await render(recorded, CanonicalSource(shown, recorded.source), purpose: DocPurpose.viewport, lod: lod),
              await render(want, CanonicalSource(shown, want.source), purpose: DocPurpose.viewport, lod: lod),
            ),
            isTrue,
            reason: 'L$lod',
          );
        }
        SourcePixels.of(shown)!.release();
        shown.dispose();
      });
    }

    test('standard photo, recorded as wide', () async {
      final pixels = SourcePixels.copyOf(photo, kW, kH);
      final doc = docs['everything']!;
      expect(
        listEquals(
          await render(onWide(doc), CanonicalSource.fromPixels(pixels, onWide(doc).source)),
          await render(doc, CanonicalSource.fromPixels(pixels, doc.source)),
        ),
        isTrue,
      );
      pixels.release();
    }, skip: kWideGain != null);
  });

  group('the whole layer does not fit in a texture', () {
    // Source regions align to 512: three cells fit, the whole layer does not.
    const w = 1600, h = 300, limit = 3100;
    late Uint8List bytes;
    late CanonicalSource big;

    setUpAll(() async {
      final picture = await photoLikeSource(w, h, sensorNoise: 4);
      bytes = await bytesOf(picture);
      picture.dispose();
      big = wideSource(widened(bytes, w, h, gain: 1.7), w, h);
    });
    tearDownAll(() => big.pixels!.release());
    setUp(() {
      TileLayer.debugTileEdge = TileLayer.debugSingleTileMaxEdge = 128;
    });
    tearDown(() {
      TileLayer.debugTileEdge = TileLayer.debugSingleTileMaxEdge = null;
      GpuLimits.debugMaxTextureSize = null;
    });

    /// No crop, only lens correction, so that the tiles together read the whole layer.
    EditDocument uncropped(String name) {
      final docs = sampleDocs(w, h);
      return onWide(docs[name]!.copyWith(geometry: docs['lens']!.geometry));
    }

    /// Clones from the other end of the photo.
    EditDocument far(EditDocument d) => d.appendRetouchStroke(
      RetouchStroke(
        stroke: strokeOf('s_far', const [Vec2(90, 150), Vec2(120, 170)], radius: 20),
        toolId: 'clone',
        toolVersion: 1,
        data: const OffsetToolData(Vec2(1440, 0)),
      ),
      newLayerId: const NodeId('r_far'),
    );

    DocRenderExecutor executor() => DocRenderExecutor(
      shaders,
      cache: TileCache(budgetBytes: 256 << 20, availableMemory: () => null),
    );

    for (final (name, gated) in [('everything', false), ('refine', false), ('denoise', false), ('everything', true)]) {
      test('tiles of $name${gated ? ' (brush with a color gate)' : ''}', () async {
        final doc = far(gated ? withAutoMask(uncropped(name)) : uncropped(name));
        final req = DocRenderRequest(document: doc, purpose: DocPurpose.viewport, source: big, outputLod: 1);
        final tiles = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 1).tiles;
        Future<Map<TileId, Uint8List>> draw(int? limit, {bool ahead = false}) async {
          GpuLimits.debugMaxTextureSize = limit;
          final ex = executor();
          if (ahead) {
            final all = DocRenderExecutor.outputLayer(doc, DocPurpose.viewport, 1).bounds;
            await ex.prewarmSource(req, all.inflate(-20));
            expect((await ex.prewarmIntermediates(req, tiles)).rendered, tiles.length);
          }
          final images = <TileId, ui.Image>{};
          await ex.renderTiles(req, tiles, (id, image) => images[id] = image);
          final out = {for (final e in images.entries) e.key: await bytesOf(e.value)};
          for (final image in images.values) {
            image.dispose();
          }
          ex.cache!.clear();
          return out;
        }

        final want = await draw(null);
        expect(want.keys.toSet(), tiles.toSet());
        for (final ahead in [false, if (name == 'everything') true]) {
          final got = await draw(limit, ahead: ahead);
          expect(got.keys.toSet(), want.keys.toSet());
          for (final id in tiles) {
            expect(listEquals(got[id], want[id]), isTrue, reason: '$id, prepared first: $ahead');
          }
        }
      });
    }

    test('painting into a component with a color gate while everything is visible: the guide does not fit in a texture and no session opens; it opens when only one side is visible', () async {
      GpuLimits.debugMaxTextureSize = limit;
      final place = placeInto(const NodeId('l_brush'), const NodeId('c_brush'));
      final base = withAutoMask(uncropped('everything'));
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      Future<LiveSession> open(Iterable<TileId> tiles) => executor().beginLive(
        DocRenderRequest(document: base, purpose: DocPurpose.viewport, source: big, outputLod: 1),
        apply: place.apply,
        targets: [for (final id in tiles) LiveTarget(layer.rectOf(id))],
      );
      await expectLater(open(layer.tiles), throwsUnsupportedError);
      (await open(layer.tiles.where((id) => id.ix < 2))).cancel();
    });

    test('while painting: tiles everywhere are visible', () async {
      LiveSession.debugWaitForCoverage = true;
      addTearDown(() => LiveSession.debugWaitForCoverage = false);
      GpuLimits.debugMaxTextureSize = limit;
      final place = placeInto(const NodeId('l_brush'), const NodeId('c_brush'));
      final base = uncropped('everything');
      DocRenderRequest req(EditDocument d) =>
          DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: big, outputLod: 1);
      final layer = DocRenderExecutor.outputLayer(base, DocPurpose.viewport, 1);
      final images = <TileId, ui.Image>{};
      await executor().renderTiles(req(base), layer.tiles, (id, image) => images[id] = image);
      // Nothing is cached, so the canonical layers of all places are prepared at the start of the
      // stroke.
      final session = await executor().beginLive(
        req(base),
        apply: place.apply,
        targets: [for (final id in layer.tiles) LiveTarget(layer.rectOf(id), image: images[id])],
      );
      final stroke = strokeOf('s_long', const [Vec2(200, 120), Vec2(700, 190), Vec2(1400, 130)], radius: 40);
      final shown = <TileRect, Uint8List>{};
      for (var n = 1; n <= stroke.points.length; n++) {
        final o = await session.update(strokePrefix(stroke, n));
        for (final e in {...?o?.images}.entries) {
          shown[e.key] = await bytesOf(e.value);
        }
        o?.dispose();
      }
      expect(shown.length, greaterThan(1));
      session.cancel();
      final want = <TileId, ui.Image>{};
      await executor().renderTiles(
        req(place.apply(base, strokeCommitted(stroke))),
        layer.tiles,
        (id, image) => want[id] = image,
      );
      for (final id in layer.tiles) {
        final got = shown[layer.rectOf(id)] ?? await bytesOf(images[id]!);
        expect(listEquals(got, await bytesOf(want[id]!)), isTrue, reason: '$id');
      }
      for (final image in [...images.values, ...want.values]) {
        image.dispose();
      }
    });
  });
}
