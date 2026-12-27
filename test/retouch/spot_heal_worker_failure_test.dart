// When a worker of the spot heal scoring exits with an error, the search ends with that error
// instead of hanging. The band of the detail map held by that worker is never finished, while the
// others wait for the coarse search. The coordinating isolate must let them go (return −1), or it
// would wait forever and keep the native memory.
//
// The pixels read back are copied to native memory and handed over. They are released exactly once
// after success, after an error and when nothing is found.
import 'dart:async';
import 'dart:ffi';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/geometry/raster_frame.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/retouch/spot_heal_search.dart';

import '../helpers/doc_v2_samples.dart';

/// Records the addresses that are allocated and not yet freed.
class _Counting implements Allocator {
  final live = <int>{};
  int allocated = 0;

  @override
  Pointer<T> allocate<T extends NativeType>(int byteCount, {int? alignment}) {
    final p = malloc.allocate<T>(byteCount, alignment: alignment);
    allocated++;
    live.add(p.address);
    return p;
  }

  @override
  void free(Pointer pointer) {
    expect(live.remove(pointer.address), isTrue, reason: 'freed twice, or not allocated here');
    malloc.free(pointer);
  }
}

void main() {
  test('a worker fails on a band of the detail map: the search ends with that error instead of hanging; without a failure the result is unchanged', () async {
    const w = 320, h = 320;
    final rnd = math.Random(7);
    final rgba = Uint8List(w * h * 4);
    for (var i = 0; i < rgba.length; i++) {
      rgba[i] = i % 4 == 3 ? 255 : rnd.nextInt(256);
    }
    final frame = RasterFrame.covering(w.toDouble(), h.toDouble(), w, h);
    final stroke = strokeOf('s', const [Vec2(160, 160), Vec2(170, 165)], radius: 6);
    final ok = await spotHealScoreInIsolates(rgba: rgba, frame: frame, stroke: stroke, workers: 3);
    expect(ok.offset, isNotNull);
    final memory = _Counting();
    for (final band in const [0, 1, 3]) {
      Object? error;
      try {
        await spotHealScoreInIsolates(rgba: rgba, frame: frame, stroke: stroke, workers: 3, debugFailBand: band, allocator: memory)
            .timeout(const Duration(seconds: 20));
      } catch (e) {
        error = e;
      }
      expect(error, isNotNull, reason: 'band $band failed: the search must end with the error');
      expect(error, isNot(isA<TimeoutException>()), reason: 'band $band failed: the search hangs (not done after 20 s)');
      expect(memory.live, isEmpty, reason: 'band $band failed: the pixels were not released');
    }
    expect(memory.allocated, 3);

    // Done, and nothing found (the stroke lies outside the image and has no ring).
    final outside = strokeOf('o', const [Vec2(-400, -400)], radius: 6);
    for (final workers in const [1, 3]) {
      final again = await spotHealScoreInIsolates(rgba: rgba, frame: frame, stroke: stroke, workers: workers, allocator: memory);
      expect(again.offset, ok.offset);
      expect(again.coarseTop, ok.coarseTop);
      final none = await spotHealScoreInIsolates(rgba: rgba, frame: frame, stroke: outside, workers: workers, allocator: memory);
      expect(none.offset, isNull);
    }
    expect((memory.allocated, memory.live.length), (7, 0));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
