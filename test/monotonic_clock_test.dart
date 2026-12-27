// Elapsed time is measured with a monotonic clock. The system time can be set back, and a throttle
// that compares with it would then stay closed until it catches up:
//
// - `TileCache` reads the free memory every 250 ms. An old reading would keep it from shrinking
//   when memory runs low.
// - `debouncedDocumentProvider` updates the preview document at most every 33 ms during a drag. The
//   preview would stop until the release.
// - `ThumbnailRenderer` draws at most one history thumbnail per second. New ones would wait.
//
// `DateTime.now()` cannot be replaced in a test, so the monotonic clock is (`debugMonotonicNow`).
// When the fake clock advances by one interval, all three react at once, even if only milliseconds
// have passed. When it stands still, no amount of real time counts. Together this shows that they
// depend on the monotonic clock alone.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/thumbnail_renderer.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/services/image/source_probe.dart';
import 'package:e4pix/state/providers.dart';
import 'package:e4pix/utils/monotonic.dart';

const _grid = SourceInfo(800, 600);

Future<ui.Image> _image(int w, int h) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(Uint8List(w * h * 4), w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

class _FixedImage extends ImageNotifier {
  _FixedImage(this.value);
  final DecodedImageState value;

  @override
  Future<DecodedImageState?> build() async => value;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// A fake monotonic clock that moves only with `now += …`.
  late Duration now;
  setUp(() {
    now = const Duration(hours: 3);
    debugMonotonicNow = () => now;
  });
  tearDown(() => debugMonotonicNow = null);

  test('TileCache：可用内存的读数每 250 ms（单调时钟）重新读一次', () async {
    var reads = 0;
    int? avail = 5000 << 20;
    final cache = TileCache(
      budgetBytes: 64 << 10,
      stopBelowBytes: TileCache.androidStopBelowBytes,
      clearBelowBytes: TileCache.androidClearBelowBytes,
      availableMemory: () {
        reads++;
        return avail;
      },
    );
    addTearDown(cache.clear);
    expect(cache.put(CacheKind.finalTile, 1, await _image(16, 16)), isTrue);
    expect(reads, 1);

    // Free memory drops below the limit for clearing. The monotonic clock has not moved, so nothing
    // is read again although 300 ms of real time have passed.
    avail = 1400 << 20;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(cache.put(CacheKind.finalTile, 2, await _image(16, 16)), isTrue);
    expect(reads, 1, reason: '单调时钟没有走：用的还是上一次的读数（不看系统时间）');

    // The monotonic clock advances 250 ms: read again, now below the limit, and cleared.
    now += TileCache.memoryCheckInterval;
    expect(cache.put(CacheKind.finalTile, 3, await _image(16, 16)), isFalse);
    expect(reads, 2);
    expect(cache.clearedByMemory, 1);
    expect(cache.length, 0);

    // From here on it is read once per interval, never in between.
    avail = 5000 << 20;
    now += TileCache.memoryCheckInterval - const Duration(milliseconds: 1);
    expect(cache.put(CacheKind.finalTile, 4, await _image(16, 16)), isFalse, reason: '还差 1 ms：仍是「下限以下」的读数');
    expect(reads, 2);
    now += const Duration(milliseconds: 1);
    expect(cache.put(CacheKind.finalTile, 5, await _image(16, 16)), isTrue);
    expect(reads, 3);
  });

  group('要真实的文档状态的', () {
    late ProviderContainer c;
    late Directory dir;

    setUp(() async {
      SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
      SourceProbe.debugClear();
      SourceProbe.debugOverride = (_) async => _grid;
      dir = Directory.systemTemp.createTempSync('e4pix_monotonic_');
    });

    tearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });

    test('debouncedDocumentProvider：拖动时每 33 ms（单调时钟）给预览一份文档', () async {
      c = ProviderContainer(
        overrides: [
          activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        ],
      );
      c.listen(documentProvider, (_, _) {});
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
      c.read(documentProvider.notifier).applyLoaded(const EditDocument(source: _grid));

      final seen = <double>[];
      c.listen(debouncedDocumentProvider, (_, next) {
        if (next != null) seen.add(next.develop.exposure);
      }, fireImmediately: true);
      expect(seen, [0.0]);
      final docs = c.read(documentProvider.notifier);

      /// Drags one step and waits until it reaches the listeners of debouncedDocumentProvider.
      /// Providers notify asynchronously; the throttle timer is not awaited.
      Future<void> drag(double v) async {
        docs.preview((d) => d.copyWith(develop: d.develop.copyWith(exposure: v)));
        await c.pump();
      }

      // A little longer than the throttle interval of 33 ms.
      const interval = Duration(milliseconds: 40);

      c.read(isUserDraggingSliderProvider.notifier).set(true);
      await c.pump();
      docs.begin();
      await drag(0.1);
      expect(seen.last, 0.1, reason: '拖动的第一步马上给');
      // The next step is in the same interval, so it waits for its end.
      await drag(0.2);
      expect(seen.last, 0.1);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(seen.last, 0.2, reason: '间隔结束时给出最新的');

      // Once the monotonic clock has advanced by one interval, the next step is passed on at once,
      // even if only milliseconds have really passed.
      now += interval;
      await drag(0.25);
      expect(seen.last, 0.25, reason: '按单调时钟已经过了一个间隔（不看系统时间）');
      now += interval;
      await drag(0.3);
      expect(seen.last, 0.3, reason: '又过了一个间隔（真的时间离上一步不到 1 ms）');

      // The monotonic clock stands still: 100 ms of real time are still the same interval, so this
      // step waits but is not lost.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await drag(0.4);
      expect(seen.last, 0.3, reason: '单调时钟没有走：还在同一个间隔里（真的时间过了 100 ms 不算）');
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(seen.last, 0.4);

      // Release: the final value is passed on at once.
      await drag(0.5);
      c.read(isUserDraggingSliderProvider.notifier).set(false);
      await c.pump();
      expect(seen.last, 0.5);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(seen.last, 0.5);
    });

    test('ThumbnailRenderer：历史缩略图一张一张来时每秒（单调时钟）最多画一张', () async {
      final image = await _image(8, 8);
      addTearDown(image.dispose);
      c = ProviderContainer(
        overrides: [
          imageNotifierProvider.overrideWith(
            () => _FixedImage(
              DecodedImageState(
                path: p.join(dir.path, 'a.jpg'),
                uiImage: image,
                width: 8,
                height: 8,
                bitsPerChannel: 8,
                decodeTime: Duration.zero,
                convertTime: Duration.zero,
              ),
            ),
          ),
          // The shaders never finish loading, so a thumbnail whose turn comes ends without drawing.
          // Only the moment of its turn matters here.
          shaderRegistryProvider.overrideWith((ref) => Completer<ShaderRegistry>().future),
        ],
      );
      // The container is not disposed: ThumbnailRenderer reads its state in onDispose, which
      // Riverpod forbids in debug mode. In the app the root ProviderScope is never disposed.
      await c.read(imageNotifierProvider.future);
      c.listen(thumbnailRendererProvider, (_, _) {});
      final thumbs = c.read(thumbnailRendererProvider.notifier);
      const doc = EditDocument(source: SourceInfo(8, 8));

      /// Whether the turn of [id] comes [within] this time, so that it is no longer queued.
      Future<bool> turned(String id, Duration within) async {
        final sw = Stopwatch()..start();
        while (c.read(thumbnailRendererProvider).rendering.contains('history:$id')) {
          if (sw.elapsed > within) return false;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        return true;
      }

      thumbs.requestFull('history', 'a', doc);
      expect(await turned('a', const Duration(milliseconds: 800)), isTrue, reason: '第一张不等');

      // The monotonic clock has advanced by one interval, so the next one gets its turn at once.
      now += ThumbnailRenderer.fullThumbInterval;
      thumbs.requestFull('history', 'b', doc);
      expect(await turned('b', const Duration(milliseconds: 600)), isTrue, reason: '按单调时钟已经过了一个间隔');

      // The monotonic clock stands still: less than one interval since the last one, so it waits.
      thumbs.requestFull('history', 'c', doc);
      expect(await turned('c', const Duration(milliseconds: 300)), isFalse, reason: '离上一张还不到 1 秒（单调时钟）');
      // Let it finish, so that nothing is left in the queue after the test.
      now += ThumbnailRenderer.fullThumbInterval;
    });
  });
}
