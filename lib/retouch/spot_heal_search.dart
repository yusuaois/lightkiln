import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import '../core/document/stroke.dart';
import '../core/geometry/raster_frame.dart';
import '../core/geometry/vec.dart';
import '../render/tiles/tile_id.dart';
import 'retouch_runtime.dart';

/// Searches the source for a spot heal on the retouched image below the stroke, read back at low
/// resolution. Returns the sample offset in C pixels (source = target + offset), or null without a
/// suitable candidate.
///
/// [rgba] holds the pixels of [window] in the search [frame], by default all of it. The search
/// reads only around the stroke, so [window] must contain [spotHealSearchWindow]; offset and scores
/// are then **bit-identical** to searching the whole frame.
///
/// Score = (mean SSD of **luminance detail** between the ring around the target and that around the
/// candidate + energy of the detail inside the source beyond that of the ring around the target) ×
/// (1 + 0.02·distance / bounds radius). Detail is luminance minus a box average of about one brush
/// radius: the membrane matches colors, so background gradients must not affect the choice, but
/// fine lines and texture must. The energy term rejects sources with strong texture inside, which
/// heal would copy.
///
/// The source stroke with the inner half of its ring must not touch the target stroke, measured by
/// the distance to the polyline. The inner half dominates the membrane M_S, and a blemish there
/// would come back inverted.
///
/// Searches all offsets within `max(8·bounds, 64 px)` in steps of half the brush radius, so that
/// periodic textures can align, then refines around the best 5 in steps of 1 pixel. Deterministic:
/// equal scores keep the first one. Stops scoring a candidate once it can no longer win, which does
/// not change the result. The coarse search can be split between workers
/// ([spotHealScoreInIsolates]) with bit-identical results, see [spotHealScore].
Vec2? searchSpotHealOffset({
  required Uint8List rgba,
  required RasterFrame frame,
  required Stroke stroke,
  TileRect? window,
}) => spotHealScore(rgba: rgba, frame: frame, stroke: stroke, window: window).offset;

/// A candidate of the coarse search: (score, dx, dy), with dx and dy in pixels of the search frame.
typedef SpotCandidate = (double, int, int);

/// Result of scoring.
class SpotHealScore {
  /// The chosen offset in C pixels (source = target + offset), or null without a suitable
  /// candidate.
  final Vec2? offset;

  /// The best 5 of the coarse search by score, then scan order. For tests.
  final List<SpotCandidate> coarseTop;

  /// Time of each part in ms, number of workers and number of candidates, for measurements.
  final Map<String, num> stats;

  const SpotHealScore(this.offset, this.coarseTop, this.stats);
}

/// Does the work of [searchSpotHealOffset] in the calling isolate, in [parts] parts.
///
/// The rows of the coarse search (one per dy) are divided between the parts, by default row i to
/// part i mod [parts], or randomly with [assignSeed]. The result is **bit-identical** for any
/// division, as long as each part scans its rows in the global order (dy outside, dx inside):
/// - Each part prunes against its own fifth best score with ≥. Candidates that set this bound were
///   scanned earlier and win ties, so a pruned candidate cannot be among the best 5 of the part,
///   let alone overall.
/// - The overall best 5 are among the best 5 of the parts. Merging sorts by (score, dy, dx), which
///   resolves ties by scan order, whatever order the parts arrive in.
/// - Every score comes from the same code with the same order of additions.
/// A single part does the refinement. [assignSeed] and [mergeOrder] are for tests.
/// [spotHealScoreInIsolates] follows the same rules, handing out blocks of rows in order to
/// whichever worker asks.
SpotHealScore spotHealScore({
  required Uint8List rgba,
  required RasterFrame frame,
  required Stroke stroke,
  TileRect? window,
  int parts = 1,
  @visibleForTesting int? assignSeed,
  @visibleForTesting List<int>? mergeOrder,
}) {
  final sw = Stopwatch()..start();
  final g = _SpotGeometry.of(frame, stroke);
  if (g == null) return const SpotHealScore(null, [], {});
  final input = _ScoreInput.prepare(rgba, frame, g, window);
  if (input == null) return const SpotHealScore(null, [], {});
  final prepUs = sw.elapsedMicroseconds;
  final n = math.max(1, parts);
  final tops = [for (var p = 0; p < n; p++) <SpotCandidate>[]];
  final rnd = assignSeed == null ? null : math.Random(assignSeed);
  for (var row = 0; row < input.fp.rows; row++) {
    _coarseRows(input, row, row + 1, tops[rnd == null ? row % n : rnd.nextInt(n)]);
  }
  final coarseUs = sw.elapsedMicroseconds;
  final top = _mergeTop([for (final p in mergeOrder ?? [for (var p = 0; p < n; p++) p]) tops[p]]);
  final offset = _refine(input, g, top);
  return SpotHealScore(offset, top, _stats(input, n, prepUs, coarseUs, sw.elapsedMicroseconds));
}

/// Scores in other isolates, away from the UI thread.
///
/// Copies [rgba] into native memory, which the search isolate and its workers read by address; it
/// is freed only after all of them have ended. With [workers] > 1, workers run the coarse search
/// and share the detail image and the target mask in native memory. The search isolate hands out
/// blocks of rows in global order to whichever worker asks, so that slower cores do less. Each
/// worker receives increasing blocks, so the rules of [spotHealScore] hold and the result is
/// bit-identical.
///
/// If a worker fails, the search ends with its error after the other workers have stopped.
/// [debugFailBand] is for tests: the worker that gets this band throws.
Future<SpotHealScore> spotHealScoreInIsolates({
  required Uint8List rgba,
  required RasterFrame frame,
  required Stroke stroke,
  TileRect? window,
  int workers = 1,
  @visibleForTesting int? debugFailBand,
  @visibleForTesting Allocator allocator = malloc,
}) async {
  final pixels = allocator<Uint8>(rgba.length);
  try {
    pixels.asTypedList(rgba.length).setAll(0, rgba);
    return await _runCoordinated(pixels.address, rgba.length, frame, stroke, window, workers, debugFailBand);
  } finally {
    allocator.free(pixels);
  }
}

/// Runs [_scoreCoordinated] in an isolate. A separate function, so that the closure carries only
/// addresses and not the pixels of its caller.
Future<SpotHealScore> _runCoordinated(
  int address,
  int length,
  RasterFrame frame,
  Stroke stroke,
  TileRect? window,
  int workers,
  int? failBand,
) => Isolate.run(() => _scoreCoordinated(address, length, frame, stroke, window, workers, failBand));

/// Returns the default number of workers: at most 3, leaving 4 cores to the UI, raster and IO
/// threads and the GPU driver. More gain little on phones, where new threads start on slow cores.
int spotScoreWorkersFor(int cores) => math.max(1, math.min(3, cores - 4));

Future<SpotHealScore> _scoreCoordinated(
  int address,
  int length,
  RasterFrame frame,
  Stroke stroke,
  TileRect? window,
  int workers,
  int? failBand,
) async {
  final rgba = Pointer<Uint8>.fromAddress(address).asTypedList(length);
  if (workers <= 1) return spotHealScore(rgba: rgba, frame: frame, stroke: stroke, window: window);
  final sw = Stopwatch()..start();
  final g = _SpotGeometry.of(frame, stroke);
  if (g == null) return const SpotHealScore(null, [], {});
  final win = window ?? TileRect(0, 0, frame.width, frame.height);
  _checkInput(rgba, win, g);
  final ww = win.width, wh = win.height, len = ww * wh;
  // Both blocks of native memory are allocated inside try, so that finally frees the first if the
  // second allocation fails.
  Pointer<Double>? detailPtr;
  Pointer<Uint8>? corePtr;
  final helpers = <Future<List<SpotCandidate>>>[];
  final requests = ReceivePort();
  try {
    detailPtr = malloc<Double>(len);
    corePtr = calloc<Uint8>(len);
    final fp = _Footprint.of(frame, g, win, corePtr.asTypedList(len));
    if (fp == null) return const SpotHealScore(null, [], {});
    // Work items: 0 ≤ t < bands is band t of the preparation (bandRows rows of the detail image),
    // and t ≥ bands is block t − bands of the coarse search (chunkRows rows of offsets). Blocks are
    // handed out only after all bands are done, because the coarse search reads the whole detail
    // image. Each worker gets about 4 bands and 8 blocks on average; small blocks let fast workers
    // take more.
    final bandRows = math.max(16, (wh + workers * 4 - 1) ~/ (workers * 4));
    final bands = (wh + bandRows - 1) ~/ bandRows;
    final chunkRows = math.max(1, fp.rows ~/ (workers * 8));
    final chunks = (fp.rows + chunkRows - 1) ~/ chunkRows;
    var nextBand = 0, bandsDone = 0, nextChunk = 0, prepUs = 0;
    final onBand = <SendPort>{};
    final waiting = <SendPort>[];
    var failed = false;
    void serve(SendPort p) {
      if (failed) {
        p.send(-1);
      } else if (nextBand < bands) {
        onBand.add(p);
        p.send(nextBand++);
      } else if (bandsDone < bands) {
        waiting.add(p);
      } else {
        p.send(nextChunk < chunks ? bands + nextChunk++ : -1);
      }
    }

    requests.listen((m) {
      // A worker asks for work, so it has finished its last item.
      final p = m as SendPort;
      if (onBand.remove(p) && ++bandsDone == bands) {
        prepUs = sw.elapsedMicroseconds;
        final queued = [...waiting];
        waiting.clear();
        queued.forEach(serve);
      }
      serve(p);
    });
    final job = _PartJob(fp, address, length, detailPtr.address, corePtr.address, g.k, bandRows, bands, chunkRows, requests.sendPort, failBand);
    // If a worker fails, its band is never finished. Release the workers waiting for the coarse
    // search with −1, and answer −1 from then on, so that the search ends with this error instead
    // of waiting forever.
    Future<List<SpotCandidate>> watched(Future<List<SpotCandidate>> part) async {
      try {
        return await part;
      } catch (_) {
        failed = true;
        final queued = [...waiting];
        waiting.clear();
        for (final q in queued) {
          q.send(-1);
        }
        rethrow;
      }
    }

    for (var p = 0; p < workers; p++) {
      helpers.add(watched(_runPart(job)));
    }
    final tops = await Future.wait(helpers);
    final coarseUs = sw.elapsedMicroseconds;
    final input = _ScoreInput.of(fp, detailPtr.asTypedList(len), corePtr.asTypedList(len));
    final top = _mergeTop(tops);
    final offset = _refine(input, g, top);
    return SpotHealScore(offset, top, _stats(input, workers, prepUs, coarseUs, sw.elapsedMicroseconds));
  } finally {
    // Free the native memory only after all workers have ended, successfully or not.
    for (final h in helpers) {
      try {
        await h;
      } catch (_) {}
    }
    requests.close();
    if (detailPtr != null) malloc.free(detailPtr);
    if (corePtr != null) calloc.free(corePtr);
  }
}

/// Runs [job] in an isolate. A separate function, so that the closure carries only [job]. Inside
/// [_scoreCoordinated] its context could include other local variables.
Future<List<SpotCandidate>> _runPart(_PartJob job) => Isolate.run(job.run);

Map<String, num> _stats(_ScoreInput input, int workers, int prepUs, int coarseUs, int endUs) => {
  'workers': workers,
  'prepMs': prepUs / 1000,
  'coarseMs': (coarseUs - prepUs) / 1000,
  'refineMs': (endUs - coarseUs) / 1000,
  'candidates': input.fp.coarseCount,
  'ringN': input.fp.ring.length,
};

/// Checks that all pixels read lie inside [win], because the hot loops below ([_scoreAt] and
/// others) have no bounds checks.
void _checkInput(Uint8List rgba, TileRect win, _SpotGeometry g) {
  final ww = win.width, wh = win.height;
  if (rgba.length != ww * wh * 4) throw ArgumentError('${rgba.length ~/ 4} pixels for a [window] of $ww×$wh');
  if (!win.contains(g.window)) throw ArgumentError('[window] $win does not contain ${g.window}, which the search reads');
}

/// What the geometry alone (frame, stroke, window) determines in a search: the bounds, the ring
/// around the target and the sample points of the footprint.
final class _Footprint {
  final int w, h, ww, wh;

  /// Bounds of the stroke with its ring, as closed intervals in pixels of the search frame.
  final int x0, y0, x1, y1;
  final int reach, step;
  final double ext;

  /// Pixel indices in the window: the ring around the target, the sample points of the source
  /// stroke with the inner half of the halo, and those inside the source stroke.
  final Int32List ring, foot, core;

  _Footprint(
    this.w,
    this.h,
    this.ww,
    this.wh,
    this.x0,
    this.y0,
    this.x1,
    this.y1,
    this.reach,
    this.step,
    this.ext,
    this.ring,
    this.foot,
    this.core,
  );

  /// Number of rows of the coarse search, one per dy: −reach, −reach + step, …
  int get rows => (2 * reach) ~/ step + 1;

  /// Number of candidates of the coarse search.
  int get coarseCount {
    var c = 0;
    for (var dy = -reach; dy <= reach; dy += step) {
      for (var dx = -reach; dx <= reach; dx += step) {
        if (dx * dx + dy * dy <= reach * reach) c++;
      }
    }
    return c;
  }

  /// Computes the footprint and writes the mask of the target stroke into [targetCore], which must
  /// have one zero byte per pixel of the window. Returns null without a ring, when nothing can be
  /// found.
  static _Footprint? of(RasterFrame frame, _SpotGeometry g, TileRect win, Uint8List targetCore) {
    final w = frame.width, h = frame.height;
    final ww = win.width, wh = win.height, wl = win.left, wt = win.top;
    if (targetCore.length != ww * wh) throw ArgumentError('length ${targetCore.length} of [targetCore] ≠ $ww×$wh');
    final x0 = g.x0, y0 = g.y0, x1 = g.x1, y1 = g.y1;
    final r = g.r, band = g.band, halo = g.halo;

    // Distance of every pixel in the bounds to the polyline.
    final bw = x1 - x0 + 1, bh = y1 - y0 + 1;
    final dist = Float64List(bw * bh);
    for (var y = y0; y <= y1; y++) {
      for (var x = x0; x <= x1; x++) {
        dist[(y - y0) * bw + (x - x0)] = g.distToPolyline(pixelCenter(x), pixelCenter(y));
      }
    }
    // Ring around the target, as pixel indices in the window.
    final ringList = <int>[];
    for (var y = y0; y <= y1; y++) {
      for (var x = x0; x <= x1; x++) {
        final d = dist[(y - y0) * bw + (x - x0)];
        if (d > r && d <= r + band) ringList.add((y - wt) * ww + (x - wl));
      }
    }
    if (ringList.isEmpty) return null;
    final ext = math.max(bw, bh) / 2;

    // Footprint: a mask of the target stroke (d ≤ r plus half a sampling step), sparse samples of
    // the source stroke with the inner half of the halo (d ≤ r + halo / 2), and sparse samples
    // inside the source stroke (d ≤ r).
    final cstep = math.max(1, (r / 3).round());
    final footList = <int>[];
    final coreList = <int>[];
    for (var y = y0; y <= y1; y++) {
      for (var x = x0; x <= x1; x++) {
        final d = dist[(y - y0) * bw + (x - x0)];
        final i = (y - wt) * ww + (x - wl);
        if (d <= r + cstep / 2) targetCore[i] = 1;
        final sampled = (x - x0) % cstep == 0 && (y - y0) % cstep == 0;
        if (sampled && d <= r + halo / 2) footList.add(i);
        if (sampled && d <= r) coreList.add(i);
      }
    }
    if (coreList.isEmpty) {
      // Tiny stroke that the sampling grid missed: use the pixel of its first point.
      final px = g.firstX.floor().clamp(0, w - 1), py = g.firstY.floor().clamp(0, h - 1);
      coreList.add((py - wt) * ww + (px - wl));
    }
    return _Footprint(
      w,
      h,
      ww,
      wh,
      x0,
      y0,
      x1,
      y1,
      g.reach,
      g.step,
      ext,
      Int32List.fromList(ringList),
      Int32List.fromList(footList),
      Int32List.fromList(coreList),
    );
  }
}

/// Everything needed for scoring: the geometry ([fp]), the detail image and two values derived from
/// it. [detail] and [targetCore] can be views of native memory.
final class _ScoreInput {
  final _Footprint fp;
  final double ringEnergy;

  /// ringDetail[j] = detail[ring[j]], stored contiguously.
  final Float64List ringDetail;
  final Float64List detail;
  final Uint8List targetCore;

  _ScoreInput._(this.fp, this.ringEnergy, this.ringDetail, this.detail, this.targetCore);

  /// Computes the energy of the ring once the detail image is ready.
  factory _ScoreInput.of(_Footprint fp, Float64List detail, Uint8List targetCore) {
    final ring = fp.ring;
    final ringN = ring.length;
    var ringEnergy = 0.0;
    for (var j = 0; j < ringN; j++) {
      final d = detail[ring[j]];
      ringEnergy += d * d;
    }
    ringEnergy /= ringN;
    return _ScoreInput._(fp, ringEnergy, Float64List.fromList([for (var j = 0; j < ringN; j++) detail[ring[j]]]), detail, targetCore);
  }

  /// Prepares everything in the calling isolate. Returns null without a ring, when nothing can be
  /// found.
  static _ScoreInput? prepare(Uint8List rgba, RasterFrame frame, _SpotGeometry g, TileRect? window) {
    final win = window ?? TileRect(0, 0, frame.width, frame.height);
    _checkInput(rgba, win, g);
    final ww = win.width, wh = win.height;
    final targetCore = Uint8List(ww * wh);
    final fp = _Footprint.of(frame, g, win, targetCore);
    if (fp == null) return null;
    // Luminance detail: luminance minus its box average, from a summed-area table. Luminance is an
    // integer in units of 1/10000 (2126 R + 7152 G + 722 B), so the sums are exact and the detail
    // of a pixel depends only on the pixels in its box. Boxes are clipped at the frame. Where
    // [window] lies inside the frame, boxes closer than k to its edge are clipped too, but the
    // search does not read those pixels (see [spotHealSearchWindow]).
    final lum = Float64List(ww * wh);
    _luminance(rgba, lum);
    final integral = Float64List((ww + 1) * (wh + 1));
    _integral(lum, integral, ww, wh);
    final detail = Float64List(ww * wh);
    _detail(lum, integral, detail, ww, wh, g.k);
    return _ScoreInput.of(fp, detail, targetCore);
  }
}

// Hot loops of the preparation, without bounds checks and generic max / min. The callers check the
// lengths.

@pragma('vm:unsafe:no-bounds-checks')
void _luminance(Uint8List rgba, Float64List lum) {
  final n = lum.length;
  for (var i = 0; i < n; i++) {
    lum[i] = (2126 * rgba[i * 4] + 7152 * rgba[i * 4 + 1] + 722 * rgba[i * 4 + 2]).toDouble();
  }
}

@pragma('vm:unsafe:no-bounds-checks')
void _integral(Float64List lum, Float64List integral, int ww, int wh) {
  final iw = ww + 1;
  for (var y = 0; y < wh; y++) {
    var row = 0.0;
    final li = y * ww, above = y * iw + 1, at = (y + 1) * iw + 1;
    for (var x = 0; x < ww; x++) {
      row += lum[li + x];
      integral[at + x] = integral[above + x] + row;
    }
  }
}

@pragma('vm:unsafe:no-bounds-checks')
void _detail(Float64List lum, Float64List integral, Float64List det, int ww, int wh, int k) {
  final iw = ww + 1;
  for (var y = 0; y < wh; y++) {
    final ya = y - k < 0 ? 0 : y - k, yb = y + k + 1 > wh ? wh : y + k + 1;
    final ra = ya * iw, rb = yb * iw;
    for (var x = 0; x < ww; x++) {
      final xa = x - k < 0 ? 0 : x - k, xb = x + k + 1 > ww ? ww : x + k + 1;
      final sum = integral[rb + xb] - integral[ra + xb] - integral[rb + xa] + integral[ra + xa];
      final area = (xb - xa) * (yb - ya);
      det[y * ww + x] = (lum[y * ww + x] * area - sum) / (10000.0 * area);
    }
  }
}

/// Computes rows [start] to [end] (exclusive) of the detail image from these rows and k rows above
/// and below. The summed-area table starts at the first row of the band. Bit-identical to the same
/// rows of the whole image, because all sums are integers up to 2^53 without rounding.
void _detailBand(Uint8List rgba, Float64List det, int ww, int wh, int k, int start, int end) {
  if (rgba.length != ww * wh * 4 || det.length != ww * wh || start < 0 || end > wh || start >= end) {
    throw ArgumentError('band of the detail image: rows $start–$end of $ww×$wh');
  }
  final r0 = start - k < 0 ? 0 : start - k, r1 = end + k > wh ? wh : end + k;
  final rows = r1 - r0;
  final lum = Float64List(ww * rows);
  _luminance(Uint8List.sublistView(rgba, r0 * ww * 4, r1 * ww * 4), lum);
  final integral = Float64List((ww + 1) * (rows + 1));
  _integral(lum, integral, ww, rows);
  _detailRows(lum, integral, det, ww, wh, k, start, end, r0);
}

@pragma('vm:unsafe:no-bounds-checks')
void _detailRows(Float64List lum, Float64List integral, Float64List det, int ww, int wh, int k, int start, int end, int r0) {
  final iw = ww + 1;
  for (var y = start; y < end; y++) {
    final ya = y - k < 0 ? 0 : y - k, yb = y + k + 1 > wh ? wh : y + k + 1;
    final ra = (ya - r0) * iw, rb = (yb - r0) * iw, li = (y - r0) * ww;
    for (var x = 0; x < ww; x++) {
      final xa = x - k < 0 ? 0 : x - k, xb = x + k + 1 > ww ? ww : x + k + 1;
      final sum = integral[rb + xb] - integral[ra + xb] - integral[rb + xa] + integral[ra + xa];
      final area = (xb - xa) * (yb - ya);
      det[y * ww + x] = (lum[li + x] * area - sum) / (10000.0 * area);
    }
  }
}

/// Computes the detail image as a whole when [bandRows] is null, otherwise in bands of [bandRows]
/// rows. For tests.
@visibleForTesting
Float64List spotDetailForTest(Uint8List rgba, int ww, int wh, int k, {int? bandRows}) {
  final det = Float64List(ww * wh);
  if (bandRows == null) {
    final lum = Float64List(ww * wh);
    _luminance(rgba, lum);
    final integral = Float64List((ww + 1) * (wh + 1));
    _integral(lum, integral, ww, wh);
    _detail(lum, integral, det, ww, wh, k);
  } else {
    for (var s = 0; s < wh; s += bandRows) {
      _detailBand(rgba, det, ww, wh, k, s, math.min(wh, s + bandRows));
    }
  }
  return det;
}

/// A worker: asks [dispatch] for work until it returns −1, writes bands of the detail image to
/// native memory, and merges blocks of the coarse search into its own best 5. [_Footprint] is
/// copied with the message (a few small arrays); pixels, detail image and target mask are accessed
/// by address.
final class _PartJob {
  final _Footprint fp;
  final int rgbaAddress, rgbaLength, detailAddress, targetCoreAddress;
  final int k, bandRows, bands, chunkRows;
  final SendPort dispatch;

  /// For tests: throws at this band, as if the worker had failed.
  final int? failBand;

  _PartJob(
    this.fp,
    this.rgbaAddress,
    this.rgbaLength,
    this.detailAddress,
    this.targetCoreAddress,
    this.k,
    this.bandRows,
    this.bands,
    this.chunkRows,
    this.dispatch,
    this.failBand,
  );

  Future<List<SpotCandidate>> run() async {
    final len = fp.ww * fp.wh;
    final rgba = Pointer<Uint8>.fromAddress(rgbaAddress).asTypedList(rgbaLength);
    final detail = Pointer<Double>.fromAddress(detailAddress).asTypedList(len);
    final targetCore = Pointer<Uint8>.fromAddress(targetCoreAddress).asTypedList(len);
    _ScoreInput? input;
    final replies = ReceivePort();
    final it = StreamIterator<Object?>(replies);
    final top = <SpotCandidate>[];
    try {
      while (true) {
        dispatch.send(replies.sendPort);
        if (!await it.moveNext()) break;
        final t = it.current! as int;
        if (t < 0) break;
        if (t < bands) {
          if (t == failBand) throw StateError('debugFailBand $t');
          _detailBand(rgba, detail, fp.ww, fp.wh, k, t * bandRows, math.min((t + 1) * bandRows, fp.wh));
        } else {
          // Handed out only after the whole detail image is done.
          input ??= _ScoreInput.of(fp, detail, targetCore);
          final c = t - bands;
          _coarseRows(input, c * chunkRows, math.min((c + 1) * chunkRows, fp.rows), top);
        }
      }
    } finally {
      await it.cancel();
      replies.close();
    }
    return top;
  }
}

/// Returns the score of candidate (dx, dy). Null when it is invalid (outside the image, or touching
/// the target) or cannot be below [limit].
///
/// Two shortcuts do not change any score:
/// - If the shifted bounds do not overlap the original ones, the footprint is not tested point by
///   point, because the target mask is 0 outside its bounds.
/// - Every 16 ring pixels, the sum is compared with a precomputed threshold. The factor (1 + 1e-9)
///   guarantees that `ssd / ringN * near ≥ limit` holds whenever it is reached.
/// No bounds checks: with |dx| and |dy| ≤ reach + step, as for all candidates, the shifted bounds
/// stay inside the window, which has a margin of reach + step + k on each side
/// ([spotHealSearchWindow], checked by [_ScoreInput.prepare]).
@pragma('vm:unsafe:no-bounds-checks')
double? _scoreAt(_ScoreInput s, int dx, int dy, double limit) {
  final fp = s.fp;
  final x0 = fp.x0, y0 = fp.y0, x1 = fp.x1, y1 = fp.y1;
  final most = fp.reach + fp.step;
  if (dx > most || -dx > most || dy > most || -dy > most) return null;
  // The source area with its ring must lie inside the image and not overlap the target.
  if (x0 + dx < 0 || y0 + dy < 0 || x1 + dx >= fp.w || y1 + dy >= fp.h) return null;
  final shift = dy * fp.ww + dx;
  if ((dx < 0 ? -dx : dx) <= x1 - x0 && (dy < 0 ? -dy : dy) <= y1 - y0) {
    final foot = fp.foot, targetCore = s.targetCore;
    for (var j = 0; j < foot.length; j++) {
      if (targetCore[foot[j] + shift] != 0) return null;
    }
  }
  // Mean SSD plus excess energy inside, slightly preferring close candidates.
  final far = math.sqrt((dx * dx + dy * dy).toDouble());
  final near = 1 + 0.02 * far / fp.ext;
  final ring = fp.ring, ringDetail = s.ringDetail, detail = s.detail;
  final ringN = ring.length;
  final stop = limit == double.infinity ? double.infinity : limit * ringN / near * (1 + 1e-9);
  var ssd = 0.0;
  for (var j = 0; j < ringN; j++) {
    final d = ringDetail[j] - detail[ring[j] + shift];
    ssd += d * d;
    if ((j & 15) == 15 && ssd >= stop) return null;
  }
  final core = fp.core;
  final coreN = core.length;
  var energy = 0.0;
  for (var j = 0; j < coreN; j++) {
    final d = detail[core[j] + shift];
    energy += d * d;
  }
  energy /= coreN;
  return (ssd / ringN + math.max(0.0, energy - s.ringEnergy)) * near;
}

/// Merges the candidates of rows [rowStart] to [rowEnd] (exclusive) of the coarse search into
/// [top], the best 5 of this part so far by score, then scan order. Row i has dy = −reach + i·step,
/// with dx ascending. The rows of a part must be passed in order.
void _coarseRows(_ScoreInput s, int rowStart, int rowEnd, List<SpotCandidate> top) {
  final reach = s.fp.reach, step = s.fp.step;
  for (var row = rowStart; row < rowEnd; row++) {
    final dy = -reach + row * step;
    for (var dx = -reach; dx <= reach; dx += step) {
      if (dx * dx + dy * dy > reach * reach) continue;
      final full = top.length == 5;
      final sc = _scoreAt(s, dx, dy, full ? top.last.$1 : double.infinity);
      // A candidate that ties with the fifth comes after it, because it was scanned later.
      if (sc == null || (full && sc >= top.last.$1)) continue;
      var at = top.length;
      while (at > 0 && top[at - 1].$1 > sc) {
        at--;
      }
      top.insert(at, (sc, dx, dy));
      if (top.length > 5) top.removeLast();
    }
  }
}

/// Merges the best 5 of each part into the overall best 5, sorted by (score, dy, dx). Ties follow
/// the scan order (dy outside, dx inside), whatever order the parts arrive in.
List<SpotCandidate> _mergeTop(List<List<SpotCandidate>> tops) {
  final all = [for (final t in tops) ...t];
  all.sort((a, b) {
    final c = a.$1.compareTo(b.$1);
    if (c != 0) return c;
    final y = a.$3.compareTo(b.$3);
    return y != 0 ? y : a.$2.compareTo(b.$2);
  });
  return all.length > 5 ? all.sublist(0, 5) : all;
}

/// Refines around the best 5 of the coarse search in steps of 1 pixel, by rank, then dy and dx
/// ascending. Only a strictly lower score replaces the best one. Returns null without candidates.
Vec2? _refine(_ScoreInput s, _SpotGeometry g, List<SpotCandidate> top) {
  if (top.isEmpty) return null;
  final step = s.fp.step;
  var best = top.first;
  for (final (_, cx, cy) in top) {
    for (var dy = cy - step; dy <= cy + step; dy++) {
      for (var dx = cx - step; dx <= cx + step; dx++) {
        final sc = _scoreAt(s, dx, dy, best.$1);
        if (sc != null && sc < best.$1) best = (sc, dx, dy);
      }
    }
  }
  return Vec2(best.$2 / g.sx, best.$3 / g.sy);
}

/// Returns the part of [frame], in pixels, that [searchSpotHealOffset] reads for [stroke], or null
/// for a stroke without points.
///
/// It is the bounds of the stroke with its ring, expanded on each side by the search radius, one
/// refinement step and the box radius k of the luminance detail, and clipped to the frame.
TileRect? spotHealSearchWindow(RasterFrame frame, Stroke stroke) => _SpotGeometry.of(frame, stroke)?.window;

/// What the frame and the stroke determine in a search, in search pixels.
class _SpotGeometry {
  final double sx, sy;

  /// Vertices of the polyline, and the direction and squared length of its segments.
  final Float64List px, py;
  final double r, band, halo;

  /// Bounds of the stroke with its ring, as closed intervals clipped to the frame.
  final int x0, y0, x1, y1;
  final int k, reach, step;
  final TileRect window;

  _SpotGeometry._(
    this.sx,
    this.sy,
    this.px,
    this.py,
    this.r,
    this.band,
    this.halo,
    this.x0,
    this.y0,
    this.x1,
    this.y1,
    this.k,
    this.reach,
    this.step,
    this.window,
  );

  double get firstX => px[0];
  double get firstY => py[0];

  static _SpotGeometry? of(RasterFrame frame, Stroke stroke) {
    final w = frame.width, h = frame.height;
    final sx = frame.width / frame.extent.width;
    final sy = frame.height / frame.extent.height;
    final n = stroke.points.length;
    if (n == 0) return null;
    final px = Float64List(n), py = Float64List(n);
    var minX = double.infinity, minY = double.infinity;
    var maxX = double.negativeInfinity, maxY = double.negativeInfinity;
    for (var i = 0; i < n; i++) {
      final x = px[i] = frame.toPixelX(stroke.points.x(i));
      final y = py[i] = frame.toPixelY(stroke.points.y(i));
      minX = math.min(minX, x);
      minY = math.min(minY, y);
      maxX = math.max(maxX, x);
      maxY = math.max(maxY, y);
    }
    final r = math.max(1.0, stroke.radius * math.sqrt(sx * sy));
    final band = math.max(2.0, 0.5 * r);
    // Halo of heal, the ring that determines the source membrane.
    final halo = healHalo(stroke) * math.sqrt(sx * sy);
    final pad = r + math.max(band, halo);
    final x0 = math.max(0, (minX - pad).floor()), y0 = math.max(0, (minY - pad).floor());
    final x1 = math.min(w - 1, (maxX + pad).ceil()), y1 = math.min(h - 1, (maxY + pad).ceil());
    final k = math.max(1, r.round());
    final ext = math.max(x1 - x0 + 1, y1 - y0 + 1) / 2;
    final reach = math.max(8 * ext, 64.0).round();
    final step = math.max(1, (r / 2).round());
    final m = reach + step + k;
    final window = TileRect(
      math.max(0, x0 - m),
      math.max(0, y0 - m),
      math.min(w, x1 + m + 1),
      math.min(h, y1 + m + 1),
    );
    return _SpotGeometry._(sx, sy, px, py, r, band, halo, x0, y0, x1, y1, k, reach, step, window);
  }

  /// Returns the distance from the pixel center (x, y) to the polyline, without allocating objects.
  double distToPolyline(double x, double y) {
    final n = px.length;
    if (n == 1) {
      final ux = x - px[0], uy = y - py[0];
      return math.sqrt(ux * ux + uy * uy);
    }
    var best = double.infinity;
    for (var i = 0; i + 1 < n; i++) {
      final ax = px[i], ay = py[i];
      final abx = px[i + 1] - ax, aby = py[i + 1] - ay;
      final l2 = abx * abx + aby * aby;
      final t = l2 == 0 ? 0.0 : (((x - ax) * abx + (y - ay) * aby) / l2).clamp(0.0, 1.0);
      final ux = x - (ax + abx * t), uy = y - (ay + aby * t);
      best = math.min(best, math.sqrt(ux * ux + uy * uy));
    }
    return best;
  }
}
