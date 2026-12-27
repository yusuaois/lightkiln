// Spot heal scoring split among workers is bit-identical to the reference: the chosen offset and
// the top 5 of the coarse search (position, raw bits of the score, order) do not depend on the
// number of workers or on the order in which their parts arrive.
//
// The reference is the single-threaded `searchSpotHealOffset`, kept in
// `test/helpers/spot_heal_search_6da6d55.dart`. Strokes are random: radius 1–40, clicks, polylines
// and long strokes with many points, at edges and corners, and with reduced frames, whose pixels
// are coarser than C. Images: synthetic photo-like ones, a flat one (all candidates tie, so the top
// 5 depend only on the scan order) and a half flat one. Blocks of a real photo (`_photoPath`) are
// added when it exists on this machine. It is not in the repository, and that group is skipped
// without it.
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/stroke.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/retouch/spot_heal_search.dart';

import '../helpers/doc_v2_samples.dart';
import '../helpers/spot_heal_search_6da6d55.dart';

const _photoPath = 'docs/plan/E4PIX_EXAMPLE/EXAMPLE/PANA7231_edited.png';

/// An image (the pixels of the search frame) and the C range it covers.
class _Img {
  final String name;
  final Uint8List rgba;
  final int w, h;
  _Img(this.name, this.rgba, this.w, this.h);
}

/// One case: image, frame ([scale] = frame pixels / C pixels), stroke, and whether [window] is
/// passed.
class _Case {
  final String name;
  final _Img img;
  final RasterFrame frame;
  final Stroke stroke;
  final bool cropped;
  _Case(this.name, this.img, this.frame, this.stroke, this.cropped);
}

int _bits(double v) => (ByteData(8)..setFloat64(0, v)).getUint64(0);

String _fmt(List<SpotCandidate> top) => [for (final (s, dx, dy) in top) '($s#${_bits(s).toRadixString(16)}, $dx, $dy)'].join(' ');

Uint8List _crop(Uint8List rgba, int w, TileRect r) {
  final out = Uint8List(r.width * r.height * 4);
  for (var y = 0; y < r.height; y++) {
    final s = ((r.top + y) * w + r.left) * 4;
    out.setRange(y * r.width * 4, (y + 1) * r.width * 4, rgba, s);
  }
  return out;
}

Future<Uint8List> _bytesOf(ui.Image img) async {
  final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// [n] random strokes on [img].
List<_Case> _randomCases(_Img img, int n, int seed) {
  final rnd = math.Random(seed);
  final out = <_Case>[];
  const radii = [1.0, 2.5, 4.0, 6.0, 8.0, 12.0, 20.0, 40.0];
  for (var i = 0; i < n; i++) {
    // Half are full-size frames, half are reduced to 1/2, with a C range of twice the pixels.
    final scale = rnd.nextBool() ? 1.0 : 0.5;
    final cw = img.w / scale, ch = img.h / scale;
    final frame = RasterFrame.covering(cw, ch, img.w, img.h);
    final r = radii[rnd.nextInt(radii.length)];
    final kind = rnd.nextInt(3); // 0 click, 1 polyline, 2 long stroke with many points
    final edge = rnd.nextDouble() < 0.35;
    double coord(double extent) {
      if (!edge) return extent * (0.15 + 0.7 * rnd.nextDouble());
      // Near the edge: less than one radius away, sometimes exactly on it.
      final d = rnd.nextDouble() * r;
      return rnd.nextBool() ? d : extent - d;
    }

    var x = coord(cw), y = coord(ch);
    final pts = <Vec2>[Vec2(x, y)];
    final count = switch (kind) {
      0 => 1,
      1 => 2 + rnd.nextInt(4),
      _ => 10 + rnd.nextInt(25),
    };
    final segment = kind == 2 ? r * (0.4 + rnd.nextDouble()) : r * (1 + 2 * rnd.nextDouble());
    var angle = rnd.nextDouble() * 2 * math.pi;
    for (var k = 1; k < count; k++) {
      angle += (rnd.nextDouble() - 0.5) * 0.8;
      x = (x + segment * math.cos(angle)).clamp(0.0, cw);
      y = (y + segment * math.sin(angle)).clamp(0.0, ch);
      pts.add(Vec2(x, y));
    }
    final stroke = strokeOf('s$i', pts, radius: r / scale);
    final name = '${img.name} #$i: radius ${r / scale} C (frame ${scale == 1 ? 'full size' : 'half size'}),'
        ' ${['click', 'polyline', 'long stroke'][kind]}, ${pts.length} points${edge ? ', at the edge' : ''}';
    out.add(_Case(name, img, frame, stroke, rnd.nextDouble() < 0.75));
  }
  return out;
}

/// Reference: the offset and the top 5 of the coarse search.
(Vec2?, List<SpotCandidate>) _reference(_Case c, Uint8List rgba, TileRect? win) {
  var top = <SpotCandidate>[];
  final offset = searchSpotHealOffsetAt6da6d55(
    rgba: rgba,
    frame: c.frame,
    stroke: c.stroke,
    window: win,
    onCoarseTop: (t) => top = t,
  );
  return (offset, top);
}

void _expectSame(String what, (Vec2?, List<SpotCandidate>) ref, SpotHealScore got) {
  final (offset, top) = ref;
  expect(got.coarseTop.length, top.length, reason: '$what: number of top candidates\nreference ${_fmt(top)}\nnow ${_fmt(got.coarseTop)}');
  for (var i = 0; i < top.length; i++) {
    final (s, dx, dy) = top[i];
    final (gs, gdx, gdy) = got.coarseTop[i];
    expect(
      (_bits(gs), gdx, gdy),
      (_bits(s), dx, dy),
      reason: '$what: place ${i + 1} of the coarse search differs\nreference ${_fmt(top)}\nnow ${_fmt(got.coarseTop)}',
    );
  }
  if (offset == null) {
    expect(got.offset, isNull, reason: what);
  } else {
    expect(got.offset, isNotNull, reason: what);
    expect((_bits(got.offset!.x), _bits(got.offset!.y)), (_bits(offset.x), _bits(offset.y)), reason: '$what: offset ${got.offset} ≠ $offset');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final images = <_Img>[];
  _Img? photo;

  setUpAll(() async {
    for (final (name, seed, noise) in [('photo-like a', 21, 3.0), ('photo-like b', 5, 0.0)]) {
      final img = await photoLikeSource(1100, 800, seed: seed, sensorNoise: noise);
      images.add(_Img(name, await _bytesOf(img), img.width, img.height));
      img.dispose();
    }
    // Equal everywhere: all valid candidates tie at 0, so the top 5 and the refined result depend
    // only on the scan order.
    final flat = Uint8List(700 * 500 * 4);
    for (var i = 0; i < flat.length; i += 4) {
      flat
        ..[i] = 120
        ..[i + 1] = 130
        ..[i + 2] = 90
        ..[i + 3] = 255;
    }
    images.add(_Img('flat', flat, 700, 500));
    // Half flat: the left half is flat, the right half photo-like, so ties are mixed with textured
    // candidates.
    final half = Uint8List.fromList(images.first.rgba);
    for (var y = 0; y < 800; y++) {
      for (var x = 0; x < 550; x++) {
        final o = (y * 1100 + x) * 4;
        half
          ..[o] = 100
          ..[o + 1] = 100
          ..[o + 2] = 100;
      }
    }
    images.add(_Img('half flat', half, 1100, 800));
    final f = File(_photoPath);
    if (f.existsSync()) {
      final codec = await ui.instantiateImageCodec(f.readAsBytesSync());
      final img = (await codec.getNextFrame()).image;
      photo = _Img('photo', await _bytesOf(img), img.width, img.height);
      img.dispose();
    }
  });

  /// The pixels of [c] and the block passed to the scoring, or the whole image without a window.
  (Uint8List, TileRect?) input(_Case c) {
    if (!c.cropped) return (c.img.rgba, null);
    final win = spotHealSearchWindow(c.frame, c.stroke)!;
    return (_crop(c.img.rgba, c.img.w, win), win);
  }

  test('coarse search in 1, 2, 3, 4 and 7 parts (in place; rows interleaved or random) is bit-identical to the reference in offset and top 5, whatever the order of the parts', () {
    final cases = [
      for (final (i, img) in images.indexed) ..._randomCases(img, img.name == 'flat' ? 10 : 16, 100 + i),
      // A few fixed strokes: tiny, huge, in a corner, long.
      _Case('click, radius 1', images[0], RasterFrame.covering(1100, 800, 1100, 800), strokeOf('p1', const [Vec2(500, 400)], radius: 1), true),
      _Case('radius 40, in the top left corner', images[0], RasterFrame.covering(1100, 800, 1100, 800), strokeOf('p2', const [Vec2(3, 2), Vec2(40, 30)], radius: 40), true),
      _Case('flat, in the bottom right corner', images[2], RasterFrame.covering(700, 500, 700, 500), strokeOf('p3', const [Vec2(699, 499)], radius: 6), false),
    ];
    final rnd = math.Random(7);
    final sw = Stopwatch()..start();
    var compared = 0, nullOffsets = 0;
    for (final c in cases) {
      final (rgba, win) = input(c);
      final ref = _reference(c, rgba, win);
      if (ref.$1 == null) nullOffsets++;
      for (final parts in const [1, 2, 3, 4, 7]) {
        final order = [for (var p = 0; p < parts; p++) p]..shuffle(rnd);
        final got = spotHealScore(rgba: rgba, frame: c.frame, stroke: c.stroke, window: win, parts: parts, mergeOrder: order);
        _expectSame('${c.name}; $parts parts with interleaved rows (merge order $order)', ref, got);
        // Rows are assigned to parts at random, and each part computes its rows in order. Handing
        // out rows dynamically to isolates gives such an assignment.
        final seed = rnd.nextInt(1 << 30);
        final rand = spotHealScore(rgba: rgba, frame: c.frame, stroke: c.stroke, window: win, parts: parts, assignSeed: seed);
        _expectSame('${c.name}; $parts parts with random rows (seed $seed)', ref, rand);
        compared += 2;
      }
    }
    // ignore: avoid_print
    print('${cases.length} strokes × 5 part counts × 2 assignments = $compared comparisons, ${sw.elapsedMilliseconds} ms (the reference found nothing for $nullOffsets strokes)');
    expect(nullOffsets, lessThan(cases.length ~/ 4), reason: 'most cases must find something, otherwise nothing is compared');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('blocks of a photo (when it exists on this machine)', () {
    final img = photo!;
    // 6 blocks of the photo, each as a frame of its own, with 4 random strokes each.
    final rnd = math.Random(3);
    final cases = <_Case>[];
    for (var b = 0; b < 6; b++) {
      const bw = 1200, bh = 900;
      final l = rnd.nextInt(img.w - bw), t = rnd.nextInt(img.h - bh);
      final block = _Img('photo block $b ($l, $t)', _crop(img.rgba, img.w, TileRect(l, t, l + bw, t + bh)), bw, bh);
      cases.addAll(_randomCases(block, 4, 300 + b));
    }
    for (final c in cases) {
      final (rgba, win) = input(c);
      final ref = _reference(c, rgba, win);
      for (final parts in const [1, 2, 3, 4, 7]) {
        final got = spotHealScore(rgba: rgba, frame: c.frame, stroke: c.stroke, window: win, parts: parts);
        _expectSame('${c.name}; $parts parts', ref, got);
      }
    }
  }, skip: File(_photoPath).existsSync() ? false : '$_photoPath does not exist on this machine', timeout: const Timeout(Duration(minutes: 2)));

  test('real isolates: 1–4 workers are bit-identical to the reference (the detail map is in native memory, read by address, and rows go to the next worker that asks)', () async {
    final cases = [
      ..._randomCases(images[0], 3, 900),
      ..._randomCases(images[2], 2, 901),
      ..._randomCases(images[3], 3, 902),
    ];
    for (final c in cases) {
      final (rgba, win) = input(c);
      final ref = _reference(c, rgba, win);
      for (final workers in const [1, 2, 3, 4]) {
        final got = await spotHealScoreInIsolates(rgba: rgba, frame: c.frame, stroke: c.stroke, window: win, workers: workers);
        _expectSame('${c.name}; $workers workers (isolates)', ref, got);
        expect(got.stats['workers'], workers);
      }
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('computing the detail map in bands of rows, with integral images only inside a band, is bit-identical to computing it at once', () {
    // A photo-like image, and a noise image of 255 and random values, which has the largest values
    // in the integral images.
    final rnd = math.Random(4);
    final noise = Uint8List.fromList([for (var i = 0; i < 300 * 257 * 4; i++) i % 4 == 3 ? 255 : (i % 7 == 0 ? 255 : rnd.nextInt(256))]);
    final photoLike = images.first;
    for (final (name, rgba, w, h) in [('photo-like', photoLike.rgba, photoLike.w, photoLike.h), ('noise', noise, 300, 257)]) {
      for (final k in const [1, 3, 8, 20, 40]) {
        final whole = spotDetailForTest(rgba, w, h, k);
        for (final band in [1, 5, 16, 77, h]) {
          final banded = spotDetailForTest(rgba, w, h, k, bandRows: band);
          var diff = 0;
          for (var i = 0; i < whole.length; i++) {
            if (_bits(whole[i]) != _bits(banded[i])) diff++;
          }
          expect(diff, 0, reason: '$name, k = $k, $band rows per band: the detail of $diff pixels differs');
        }
      }
    }
  });

  test('default number of workers: leaves 4 cores free, at most 3', () {
    expect([for (final n in [1, 2, 4, 5, 6, 8, 12, 16, 32]) spotScoreWorkersFor(n)], [1, 1, 1, 1, 2, 3, 3, 3, 3]);
  });
}
