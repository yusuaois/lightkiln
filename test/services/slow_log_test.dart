import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/services/debug/slow_log.dart';
import 'package:lightkiln/utils/monotonic.dart';

import '../helpers/log_lines.dart';

/// All in milliseconds.
FrameTiming _frame({int wait = 0, int build = 5, int queue = 0, int raster = 5}) {
  var at = 0;
  int after(int ms) => at += ms * 1000;
  return FrameTiming(
    vsyncStart: after(0),
    buildStart: after(wait),
    buildFinish: after(build),
    rasterStart: after(queue),
    rasterFinish: after(raster),
    rasterFinishWallTime: 0,
  );
}

void main() {
  var now = Duration.zero;
  setUp(() {
    now = Duration.zero;
    debugMonotonicNow = () => now;
    addTearDown(() => debugMonotonicNow = null);
  });

  group('frames', () {
    late SlowFrames frames;
    setUp(() => frames = SlowFrames());

    /// One second with [timings].
    void second(List<FrameTiming> timings) {
      now += const Duration(seconds: 1);
      frames.add(timings);
    }

    test('a few slow ones, as when a photo opens, are not worth a line', () async {
      final lines = await logLines(() {
        for (var i = 0; i < 200; i++) {
          second([_frame(), if (i % 5 == 0) _frame(raster: 300)]);
        }
      });
      expect(lines, isEmpty);
    });

    test('many slow ones: a line every 30 seconds, with the longest one', () async {
      final lines = await logLines(() {
        for (var i = 0; i < 65; i++) {
          second([
            _frame(raster: 90),
            _frame(raster: 120),
            if (i == 3) _frame(wait: 2, build: 30, queue: 300, raster: 40),
          ]);
        }
      });
      expect(lines, [
        '[Frames] 32 frames took more than 100 ms within 30.0 s, the longest 372 ms: '
            'wait 2 ms, build 30 ms, queue 300 ms, raster 40 ms',
        '[Frames] 31 frames took more than 100 ms within 30.0 s, the longest 125 ms: '
            'wait 0 ms, build 5 ms, queue 0 ms, raster 120 ms',
      ]);
    });

    test('a frozen app: at once, then at most every 10 seconds', () async {
      final lines = await logLines(() {
        second([_frame(), _frame(wait: 5000)]);
        for (var i = 0; i < 12; i++) {
          second([_frame(build: 800)]);
        }
      });
      expect(lines, [
        '[Frames] a frame took 5010 ms: wait 5000 ms, build 5 ms, queue 0 ms, raster 5 ms',
        '[Frames] 10 frames took more than 100 ms within 9.0 s, the longest 805 ms: '
            'wait 0 ms, build 800 ms, queue 0 ms, raster 5 ms',
      ]);
    });
  });

  test('a picture that comes long after the last change is logged once, with its edits', () async {
    const document = EditDocument(source: SourceInfo(600, 400), develop: DevelopParams(denoiseLuma: 40));
    final picture = SlowPicture();
    final lines = await logLines(() {
      void render(int ms) {
        now += Duration(milliseconds: ms);
        picture.done(document);
      }

      render(5000);
      picture.change();
      render(1900);
      picture.change();
      now += const Duration(seconds: 3);
      picture.change();
      render(5260);
      render(5000);
    });
    expect(lines, ['[ViewportRender] the picture was finished 5.3 s after the last change, edits: denoiseLuma 40.00']);
  });

  test('time during which the preview was hidden does not count', () async {
    const document = EditDocument(source: SourceInfo(600, 400));
    final picture = SlowPicture();
    final lines = await logLines(() {
      void seconds(int count) => now += Duration(seconds: count);

      picture.change();
      seconds(25);
      picture.shown();
      seconds(1);
      picture.done(document);
      // Nothing waits for its picture now, so a render some time after coming back is not late.
      picture.shown();
      seconds(25);
      picture.done(document);
      picture.change();
      seconds(25);
      picture.shown();
      seconds(3);
      picture.done(document);
    });
    expect(lines, ['[ViewportRender] the picture was finished 3.0 s after the last change, edits: no edits']);
  });
}
