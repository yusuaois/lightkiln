// 量「过了多久」用单调时钟，不用系统时间（阶段 6 审查的收尾：上一轮第 14 项 b 修了调度器，这里是同一类的三处）。
//
// 系统时间会被改（用户调时间、换时区、NTP 往回校）。按 `DateTime.now()` 记「上一次是什么时候」的节流，在时间
// 往回调之后「离上一次还不到一个间隔」一直成立，直到系统时间追上原来的时刻：
//   - `TileCache`：可用内存每 250 ms 读一次。往回调之后一直用旧的读数，内存掉到下限以下也不收紧、不清空；
//   - `debouncedDocumentProvider`：拖滑块时预览用的文档最多 33 ms 更新一次。往回调之后每一步都被推迟到
//     「33 ms + 调回去的那么久」之后，预览在松手之前不再更新；
//   - `ThumbnailRenderer`：历史缩略图一张一张来时每秒最多画一张。往回调之后新的缩略图要等调回去的那么久才画。
//
// 系统时间在测试里换不了（`DateTime.now()` 没有注入点），所以这里换的是单调时钟（`debugMonotonicNow`）：
// 假的时钟走了一个间隔，行为马上跟上，哪怕真的时间只过了几毫秒；假的时钟不走，真的时间过去多少都不算。
// 两条合起来说明这三处只看单调时钟——系统时间怎么跳都影响不到它们。改之前（读 `DateTime.now()`）两条都不成立。
// `test/architecture_test.dart` 另有一条：lib/ 里的 `DateTime.now()` 只能当时间戳用，逐处列在白名单里。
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

  /// 假的单调时钟：只有测试里 `now += …` 时才走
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

    // 可用内存掉到「清空」的下限以下。单调时钟没有走：还在同一个 250 ms 里，不重新读——真的时间过了 300 ms 也不算
    avail = 1400 << 20;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(cache.put(CacheKind.finalTile, 2, await _image(16, 16)), isTrue);
    expect(reads, 1, reason: '单调时钟没有走：用的还是上一次的读数（不看系统时间）');

    // 单调时钟走了 250 ms：重新读，读到下限以下，清空
    now += TileCache.memoryCheckInterval;
    expect(cache.put(CacheKind.finalTile, 3, await _image(16, 16)), isFalse);
    expect(reads, 2);
    expect(cache.clearedByMemory, 1);
    expect(cache.length, 0);

    // 再往后：每过一个间隔读一次，中间不读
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

      /// 拖一步，等这一步传到 debouncedDocumentProvider 的监听者（provider 的通知是异步的；不等节流的计时器）
      Future<void> drag(double v) async {
        docs.preview((d) => d.copyWith(develop: d.develop.copyWith(exposure: v)));
        await c.pump();
      }

      // 比节流的间隔（33 ms）长一点
      const interval = Duration(milliseconds: 40);

      c.read(isUserDraggingSliderProvider.notifier).set(true);
      await c.pump();
      docs.begin();
      await drag(0.1);
      expect(seen.last, 0.1, reason: '拖动的第一步马上给');
      // 紧接着的一步：还在同一个间隔里，推迟到间隔结束
      await drag(0.2);
      expect(seen.last, 0.1);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(seen.last, 0.2, reason: '间隔结束时给出最新的');

      // 单调时钟走了一个间隔：下一步马上给，哪怕真的时间只过了几毫秒
      now += interval;
      await drag(0.25);
      expect(seen.last, 0.25, reason: '按单调时钟已经过了一个间隔（不看系统时间）');
      now += interval;
      await drag(0.3);
      expect(seen.last, 0.3, reason: '又过了一个间隔（真的时间离上一步不到 1 ms）');

      // 单调时钟没有走：真的时间过了 100 ms 也还算在同一个间隔里，这一步推迟（不丢）
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await drag(0.4);
      expect(seen.last, 0.3, reason: '单调时钟没有走：还在同一个间隔里（真的时间过了 100 ms 不算）');
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(seen.last, 0.4);

      // 松手：最终值立即给出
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
          // shader 一直没有加载完：轮到的那一张什么都不画就结束，这里只看「什么时候轮到」
          shaderRegistryProvider.overrideWith((ref) => Completer<ShaderRegistry>().future),
        ],
      );
      // 不 dispose 容器：ThumbnailRenderer 的 onDispose 里读 state，Riverpod 在调试模式下不允许（app 里根
      // ProviderScope 不销毁，不会触发）
      await c.read(imageNotifierProvider.future);
      c.listen(thumbnailRendererProvider, (_, _) {});
      final thumbs = c.read(thumbnailRendererProvider.notifier);
      const doc = EditDocument(source: SourceInfo(8, 8));

      /// [id] 在 [within] 之内轮到了（不再排着队）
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

      // 单调时钟走了一个间隔：下一张马上轮到（原来按 DateTime.now() 算：要真的等够 1 秒；系统时间往回调过的话，
      // 等的是「1 秒 + 调回去的那么久」）
      now += ThumbnailRenderer.fullThumbInterval;
      thumbs.requestFull('history', 'b', doc);
      expect(await turned('b', const Duration(milliseconds: 600)), isTrue, reason: '按单调时钟已经过了一个间隔');

      // 单调时钟没有走：离上一张不到一个间隔，等着
      thumbs.requestFull('history', 'c', doc);
      expect(await turned('c', const Duration(milliseconds: 300)), isFalse, reason: '离上一张还不到 1 秒（单调时钟）');
      // 让它等完之后轮到（测试结束之后队列里不留东西）
      now += ThumbnailRenderer.fullThumbInterval;
    });
  });
}
