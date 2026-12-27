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

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/thumbnail_renderer.dart';
import 'package:lightkiln/render/tiles/tile_cache.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/utils/monotonic.dart';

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

  test('TileCache: reads the free memory again every 250 ms of the monotonic clock', () async {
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
    expect(reads, 1, reason: 'the monotonic clock has not moved, so the last reading is still used');

    // The monotonic clock advances 250 ms: read again, now below the limit, and cleared.
    now += TileCache.memoryCheckInterval;
    expect(cache.put(CacheKind.finalTile, 3, await _image(16, 16)), isFalse);
    expect(reads, 2);
    expect(cache.clearedByMemory, 1);
    expect(cache.length, 0);

    // From here on it is read once per interval, never in between.
    avail = 5000 << 20;
    now += TileCache.memoryCheckInterval - const Duration(milliseconds: 1);
    expect(cache.put(CacheKind.finalTile, 4, await _image(16, 16)), isFalse, reason: '1 ms short: still the reading below the limit');
    expect(reads, 2);
    now += const Duration(milliseconds: 1);
    expect(cache.put(CacheKind.finalTile, 5, await _image(16, 16)), isTrue);
    expect(reads, 3);
  });

  group('with real document state', () {
    late ProviderContainer c;
    late Directory dir;

    setUp(() async {
      SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
      SourceProbe.debugClear();
      SourceProbe.debugOverride = (_) async => _grid;
      dir = Directory.systemTemp.createTempSync('lightkiln_monotonic_');
    });

    tearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });

    test('debouncedDocumentProvider: during a drag the preview gets a document every 33 ms of the monotonic clock', () async {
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
      expect(seen.last, 0.1, reason: 'the first step of a drag is passed on at once');
      // The next step is in the same interval, so it waits for its end.
      await drag(0.2);
      expect(seen.last, 0.1);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(seen.last, 0.2, reason: 'the end of the interval passes on the latest one');

      // Once the monotonic clock has advanced by one interval, the next step is passed on at once,
      // even if only milliseconds have really passed.
      now += interval;
      await drag(0.25);
      expect(seen.last, 0.25, reason: 'one interval has passed on the monotonic clock, whatever the system time says');
      now += interval;
      await drag(0.3);
      expect(seen.last, 0.3, reason: 'another interval has passed (less than 1 ms of real time)');

      // The monotonic clock stands still: 100 ms of real time are still the same interval, so this
      // step waits but is not lost.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await drag(0.4);
      expect(seen.last, 0.3, reason: 'the monotonic clock stands still, so this is the same interval despite 100 ms of real time');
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

    test('ThumbnailRenderer: draws at most one history thumbnail per second of the monotonic clock', () async {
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
      expect(await turned('a', const Duration(milliseconds: 800)), isTrue, reason: 'the first one does not wait');

      // The monotonic clock has advanced by one interval, so the next one gets its turn at once.
      now += ThumbnailRenderer.fullThumbInterval;
      thumbs.requestFull('history', 'b', doc);
      expect(await turned('b', const Duration(milliseconds: 600)), isTrue, reason: 'one interval has passed on the monotonic clock');

      // The monotonic clock stands still: less than one interval since the last one, so it waits.
      thumbs.requestFull('history', 'c', doc);
      expect(await turned('c', const Duration(milliseconds: 300)), isFalse, reason: 'less than 1 second since the last one on the monotonic clock');
      // Let it finish, so that nothing is left in the queue after the test.
      now += ThumbnailRenderer.fullThumbInterval;
    });
  });
}
