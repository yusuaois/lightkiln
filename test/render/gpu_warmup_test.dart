// Shader warmup (render/gpu_warmup.dart): after the first photo is shown, the shaders of all node
// types are compiled. The tasks run one after another without needing new frames, and wait while
// the user is busy.
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show Size;
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/render/gpu_warmup.dart';
import 'package:e4pix/state/providers.dart';

import '../helpers/doc_v2_samples.dart';
import '../helpers/viewport_harness.dart';

Future<ui.Image> _sample() async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder);
  final picture = recorder.endRecording();
  try {
    return await picture.toImage(1, 1);
  } finally {
    picture.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(debugResetWarmup);
  tearDown(debugResetWarmup);

  /// There are no new frames in this test, so every task has to start the next one itself.
  Future<List<String>> run(
    List<String> names, {
    ui.Image? sample,
    bool Function()? isMounted,
    bool Function()? idle,
    Set<String> failing = const {},
    void Function(String)? onTask,
  }) async {
    final done = <String>[];
    await runWarmupChain(
      [
        for (final n in names)
          (
            n,
            () async {
              done.add(n);
              onTask?.call(n);
              if (failing.contains(n)) throw StateError(n);
            },
          ),
      ],
      sample ?? await _sample(),
      isMounted: isMounted ?? () => true,
      idle: idle ?? () => true,
    ).timeout(const Duration(seconds: 5));
    return done;
  }

  test('画面静止、没有新的帧时也一份一份做完，样图最后释放', () async {
    final sample = await _sample();
    expect(await run(['a', 'b', 'c'], sample: sample), ['a', 'b', 'c']);
    expect(sample.debugDisposed, isTrue);
    expect(await run(['a']), isEmpty, reason: '整个进程只预热一次');
  });

  test('有人在操作时等着，空下来接着做剩下的', () async {
    var idle = true;
    final done = <String>[];
    // The user becomes busy when the first task is done.
    final all = run(
      ['a', 'b', 'c'],
      idle: () => idle,
      onTask: (n) {
        done.add(n);
        if (n == 'a') idle = false;
      },
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(done, ['a']);
    idle = true;
    expect(await all, ['a', 'b', 'c']);
  });

  test('一份失败了接着做后面的', () async {
    expect(await run(['a', 'b', 'c'], failing: {'b'}), ['a', 'b', 'c']);
  });

  test('中途不在了就停下、样图释放；下一次从头做', () async {
    var mounted = true;
    final sample = await _sample();
    expect(
      await run(['a', 'b'], sample: sample, isMounted: () => mounted, onTask: (_) => mounted = false),
      ['a'],
    );
    expect(sample.debugDisposed, isTrue);
    expect(await run(['a', 'b']), ['a', 'b']);
  });

  test('打开照片之后停着不动：各种节点都预热一遍', () async {
    final lines = <String>[], print = debugPrint;
    debugPrint = (m, {wrapWidth}) => lines.add(m ?? '');
    addTearDown(() => debugPrint = print);
    final image = await photoLikeSource(200, 150, sensorNoise: 3);
    addTearDown(image.dispose);
    final h = await ViewportHarness.create(image: image, display: const Size(100, 75), idleEdge: 130, draggingEdge: 70);
    addTearDown(h.dispose);
    h.setDoc(sampleDocs(200, 150)['locals']!);
    // The picture is there but the user is still dragging a slider: do nothing.
    h.setDragging(true);
    for (var i = 0; i < 500 && h.state.base == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(h.state.base, isNotNull);
    await Future<void>.delayed(RenderScheduler.kIdleBeforePrefetch * 2);
    expect(lines.where((l) => l.startsWith('[Warmup]')), isEmpty);
    h.setDragging(false);
    final step = RegExp(r'^\[Warmup\] \S+ \((\d+)/(\d+)\)$');
    bool finished() => lines.map(step.firstMatch).any((m) => m != null && m[1] == m[2]);
    for (var i = 0; i < 1000 && !finished(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(finished(), isTrue, reason: '停在半路：$lines');
    expect(lines.where((l) => l.contains('failed')), isEmpty);
  });
}
