// 源图那一层的让路（污点修复的搜索从全尺寸的像素算规范层：块之间、缩放之前是渲染的检查点；m = 0 时分块上传
// 再拼）：让过路 ≡ 没让路 ≡ 整张上传，逐字节。别的渲染不让路、不分块（`_Run.yieldingBlock` 只有搜索、源图的预加载打开）。
// 搜索途中取消（分块途中、整层那条路途中）：活着的图只有缓存里的，在同一个缓存上接着搜 ≡ 从头搜。
//
// 主机是 Skia（另存要读回），m = 0 默认整张上传：分块那条路用 `debugBlockLevel0` 打开，块的边长用
// `DocRenderExecutor.debugSourceBlock` 调小（设备上 Impeller 默认就分块）
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/source_pixels.dart';
import 'package:e4pix/render/source_pyramid.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';
import '../../helpers/viewport_harness.dart' show LiveImages;

const _w = 1300, _h = 900;

Future<Uint8List> _bytes(ui.Image img) async =>
    (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();

int _diff(Uint8List a, Uint8List b) {
  if (a.length != b.length) return -1;
  var n = 0;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) n++;
  }
  return n;
}

EditDocument _doc() => EditDocument(
  source: sourceOf(_w, _h),
  develop: const DevelopParams(denoiseLuma: 30),
  retouch: RetouchStack(
    layers: [
      RetouchLayer(
        id: const NodeId('r'),
        strokes: [
          RetouchStroke(
            stroke: strokeOf('c', const [Vec2(500, 400), Vec2(620, 430)], radius: 24, hardness: 0.7),
            toolId: 'clone',
            toolVersion: 1,
            data: const OffsetToolData(Vec2(160, -120)),
          ),
          RetouchStroke(
            stroke: strokeOf('h', const [Vec2(900, 600), Vec2(960, 640)], radius: 18, hardness: 0.6),
            toolId: 'heal',
            toolVersion: 1,
            data: const OffsetToolData(Vec2(-200, 80)),
          ),
        ],
      ),
    ],
  ),
);

/// 等到活着的图只剩缓存里的，最多 2 秒：真机上限量的读回各拿着一张 1×1 的小图，晚一点才放
Future<void> _settled(LiveImages live, TileCache cache) async {
  for (var i = 0; i < 400 && live.count != cache.length; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late ShaderRegistry shaders;
  late ui.Image image, level;
  late SourcePixels pixels;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, seed: 8, sensorNoise: 2);
    pixels = SourcePixels.copyOf(await _bytes(image), _w, _h);
    // 像 RAW 那样：手里的图是第 1 层，全尺寸的像素挂在它上面
    level = await pyramidLevelFromPixels(shaders, pixels, 1);
    SourcePixels.attach(level, pixels);
  });

  tearDown(() {
    debugBlockLevel0 = null;
    DocRenderExecutor.debugSourceBlock = null;
  });

  tearDownAll(() {
    image.dispose();
    level.dispose();
  });

  test('① 金字塔分块：块之间暂停 ≡ 不暂停；m = 0 分块再拼 ≡ 整张上传（整层、一块区域）', () async {
    final whole0 = await pixels.upload(const TileRect(0, 0, _w, _h));
    final ref0 = await _bytes(whole0);
    whole0.dispose();
    const region = TileRect(130, 70, 1090, 830);
    final regionImg = await pixels.upload(region);
    final refRegion = await _bytes(regionImg);
    regionImg.dispose();
    for (final m in [0, 1, 2]) {
      for (final r in [null, region]) {
        debugBlockLevel0 = null;
        final plain = await pyramidLevelFromPixels(shaders, pixels, m, block: 256, region: m == 0 ? r : null);
        final plainBytes = await _bytes(plain);
        plain.dispose();
        debugBlockLevel0 = true;
        var paused = 0;
        final yielded = await pyramidLevelFromPixels(
          shaders,
          pixels,
          m,
          block: 256,
          region: m == 0 ? r : null,
          blockLevel0: true,
          checkpoint: () async {
            paused++;
            await Future<void>.delayed(const Duration(milliseconds: 2));
          },
        );
        final yieldedBytes = await _bytes(yielded);
        yielded.dispose();
        final what = 'm = $m${m == 0 && r != null ? '，区域 $r' : ''}';
        expect(paused, greaterThan(2), reason: '$what：块之间要停过');
        expect(_diff(yieldedBytes, plainBytes), 0, reason: '$what：暂停过的 ≠ 没暂停的');
        if (m == 0) expect(_diff(yieldedBytes, r == null ? ref0 : refRegion), 0, reason: '$what：分块再拼 ≠ 整张上传');
      }
    }
  });

  test('② 污点修复的搜索：源图那一层（非金字塔 frame，比手里的图细）每个检查点都暂停 ≡ 不暂停 ≡ 整张上传', () async {
    final doc = _doc();
    // 半径 10 C px：搜索的 frame 按「半径缩到 8 个像素」缩小，不是金字塔的某一层，比手里的第 1 层细
    final spot = RetouchStroke(
      stroke: strokeOf('s', const [Vec2(640, 300), Vec2(680, 310)], radius: 10, hardness: 0.6),
      toolId: 'spotHeal',
      toolVersion: 1,
      data: SpotHealData.pending,
    );
    final d = doc.copyWith(
      retouch: RetouchStack(
        layers: [doc.retouch.layers.single.copyWith(strokes: [...doc.retouch.layers.single.strokes, spot])],
      ),
    );
    final frame = DocRenderExecutor.spotSearchFrame(d.source, spot.stroke);
    expect(frame.width > level.width && frame.width < _w, isTrue, reason: '$frame 要比手里的图细、比全尺寸粗');
    var pauses = 0;
    Future<(Uint8List, Vec2?)> search({required bool yieldEverywhere}) async {
      pauses = 0;
      Uint8List? got;
      DocRenderExecutor.debugSpotInput = (rgba, f, w) => got = Uint8List.fromList(rgba);
      try {
        final offset = await DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 256 << 20)).searchSpotHeal(
          d,
          spot.id,
          CanonicalSource(level, d.source),
          pause: yieldEverywhere
              ? () {
                  pauses++;
                  return Future<void>.delayed(const Duration(milliseconds: 1));
                }
              : null,
        );
        return (got!, offset);
      } finally {
        DocRenderExecutor.debugSpotInput = null;
      }
    }

    DocRenderExecutor.spotScoreInIsolate = false;
    try {
      debugBlockLevel0 = false;
      final (whole, wholeOffset) = await search(yieldEverywhere: false);
      final wholePauses = (await search(yieldEverywhere: true), pauses).$2;
      debugBlockLevel0 = true;
      DocRenderExecutor.debugSourceBlock = 256;
      final (plain, plainOffset) = await search(yieldEverywhere: false);
      final (yielded, yieldedOffset) = await search(yieldEverywhere: true);
      expect(_diff(plain, whole), 0, reason: '分块上传 ≠ 整张上传（读回的那一块）');
      expect(_diff(yielded, plain), 0, reason: '暂停过的 ≠ 没暂停的（读回的那一块）');
      expect([plainOffset, yieldedOffset], [wholeOffset, wholeOffset]);
      // 1300×900 按 256 分成 6 × 4 块：块之间多出 23 个检查点，缩放之前一个
      expect(pauses, greaterThanOrEqualTo(wholePauses + 23), reason: '块之间要停过（整张上传时 $wholePauses 次）');
    } finally {
      DocRenderExecutor.spotScoreInIsolate = true;
    }
  });

  test('③ 别的渲染不让路、不分块：非金字塔 frame 的整层渲染里暂停的次数与原来相同', () async {
    final doc = _doc();
    final frame = RasterFrame.covering(_w.toDouble(), _h.toDouble(), 1061, 735);
    var pauses = 0;
    Future<Uint8List> run() async {
      final r = await DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 256 << 20)).render(
        DocRenderRequest(
          document: doc,
          purpose: DocPurpose.historySnapshot,
          source: CanonicalSource(level, doc.source),
          canonicalFrame: frame,
          pause: () {
            pauses++;
            return null;
          },
        ),
      );
      final b = await _bytes(r.image);
      r.image.dispose();
      return b;
    }

    debugBlockLevel0 = false;
    final whole = await run();
    final wholePauses = pauses;
    pauses = 0;
    debugBlockLevel0 = true;
    DocRenderExecutor.debugSourceBlock = 256;
    final again = await run();
    expect(pauses, wholePauses, reason: '整层渲染不该在源图的块之间多停');
    expect(_diff(again, whole), 0);
  });

  test('④ 搜索途中取消（源图那一层分块途中、整层那条路途中）：活着的图只有缓存里的；在同一个缓存上接着搜 ≡ 从头搜', () async {
    final doc = _doc();
    final spot = RetouchStroke(
      stroke: strokeOf('s', const [Vec2(640, 300), Vec2(680, 310)], radius: 10, hardness: 0.6),
      toolId: 'spotHeal',
      toolVersion: 1,
      data: SpotHealData.pending,
    );
    final d = doc.copyWith(
      retouch: RetouchStack(
        layers: [doc.retouch.layers.single.copyWith(strokes: [...doc.retouch.layers.single.strokes, spot])],
      ),
    );
    // 第 [cancelAt] 个检查点上取消（0：不取消）
    var cancelAt = 0, pauses = 0;
    var cancelled = false;
    Future<(Uint8List, Vec2?)> search(TileCache cache) async {
      pauses = 0;
      cancelled = false;
      Uint8List? got;
      DocRenderExecutor.debugSpotInput = (rgba, f, w) => got = Uint8List.fromList(rgba);
      try {
        final offset = await DocRenderExecutor(shaders, cache: cache).searchSpotHeal(
          d,
          spot.id,
          CanonicalSource(level, d.source),
          isCancelled: () => cancelled,
          pause: () {
            if (++pauses != cancelAt) return null;
            cancelled = true;
            return Future<void>.value();
          },
        );
        return (got!, offset);
      } finally {
        DocRenderExecutor.debugSpotInput = null;
      }
    }

    DocRenderExecutor.spotScoreInIsolate = false;
    debugBlockLevel0 = true;
    DocRenderExecutor.debugSourceBlock = 256;
    try {
      for (final whole in [false, true]) {
        DocRenderExecutor.debugSpotWholeLayer = whole;
        cancelAt = 0;
        final (ref, refOffset) = await search(TileCache(budgetBytes: 256 << 20));
        final total = pauses;
        // 1300×900 按 256 分成 6 × 4 块：块之间 23 个检查点
        expect(total, greaterThan(23), reason: 'whole=$whole');
        // 每三个检查点取一个，加上最后一个
        for (final k in [for (var k = 1; k < total; k += 3) k, total]) {
          final what = 'whole=$whole，第 $k / $total 个检查点上取消';
          final cache = TileCache(budgetBytes: 256 << 20);
          final live = LiveImages();
          try {
            cancelAt = k;
            await expectLater(search(cache), throwsA(isA<DocRenderCancelled>()), reason: what);
            await _settled(live, cache);
            expect(live.count, cache.length, reason: '$what：活着的图只有缓存里的');
            cancelAt = 0;
            final (got, offset) = await search(cache);
            expect(_diff(got, ref), 0, reason: '$what：接着搜读回的那一块 ≠ 从头搜');
            expect(offset, refOffset, reason: what);
            await _settled(live, cache);
            expect(live.count, cache.length, reason: what);
            cache.clear();
            expect(live.count, 0, reason: what);
          } finally {
            live.stop();
          }
        }
      }
    } finally {
      DocRenderExecutor.debugSpotWholeLayer = null;
      DocRenderExecutor.spotScoreInIsolate = true;
    }
  }, timeout: const Timeout(Duration(minutes: 4)));

  test('⑤ 源图的预加载：1024 一块地传，块之间停；途中取消不留图，再来一次 ≡ 整张上传', () async {
    debugBlockLevel0 = true;
    final doc = EditDocument(source: sourceOf(_w, _h));
    var cancelled = false;
    Future<int> prewarm(TileCache cache, {bool cancel = false}) async {
      cancelled = false;
      final before = SourcePixels.debugUploadedPixels;
      final job = DocRenderExecutor(shaders, cache: cache).prewarmSource(
        DocRenderRequest(
          document: doc,
          purpose: DocPurpose.viewport,
          source: CanonicalSource(level, doc.source),
          outputLod: 0,
          prefetch: true,
          isCancelled: () => cancelled,
          pause: () {
            cancelled = cancel;
            return cancel ? Future<void>.value() : null;
          },
        ),
        const TileRect(100, 100, 1250, 880),
      );
      cancel ? await expectLater(job, throwsA(isA<DocRenderCancelled>())) : await job;
      return SourcePixels.debugUploadedPixels - before;
    }

    final cache = TileCache(budgetBytes: 256 << 20);
    final live = LiveImages();
    try {
      expect(await prewarm(cache, cancel: true), 1024 * _h, reason: '停在第二块之前');
      await _settled(live, cache);
      expect((live.count, cache.length), (0, 0));
      expect(await prewarm(cache), _w * _h);
      await _settled(live, cache);
      expect((live.count, cache.length), (1, 1));
      final got = await _bytes(cache.debugImages.single.$2);
      expect(_diff(got, await _bytes(image)), 0);
      expect(await prewarm(cache), 0, reason: '缓存里已经有了');
    } finally {
      live.stop();
      cache.clear();
    }
  });
}
