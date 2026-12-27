// 污点修复打分的 worker 出错退出时，搜索带着这个错结束，不卡住：算细节图的一带时出错的那个 worker 手上的那一带永远
// 算不完，别的 worker 算完自己的带之后排队等粗搜的活——协调的 isolate 要把它们放走（回 −1），不然它一直等、原生内存
// 也不放。读回来的像素拷进原生内存交出去：算完、出错、搜不到时都放掉，只放一次
import 'dart:async';
import 'dart:ffi';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/retouch/spot_heal_search.dart';

import '../helpers/doc_v2_samples.dart';

/// 记着分配了、还没放的地址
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
    expect(live.remove(pointer.address), isTrue, reason: '放了两次，或者不是这里分配的');
    malloc.free(pointer);
  }
}

void main() {
  test('一个 worker 算细节图的一带时出错：搜索带着错结束（不卡住）；别的带、粗搜照常时结果不变', () async {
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
      expect(error, isNotNull, reason: '第 $band 带出错：搜索要带着错结束');
      expect(error, isNot(isA<TimeoutException>()), reason: '第 $band 带出错：搜索卡住了（20 s 没有结束）');
      expect(memory.live, isEmpty, reason: '第 $band 带出错：像素没有放掉');
    }
    expect(memory.allocated, 3);

    // 算完、搜不到（笔画在图外，没有外一圈）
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
