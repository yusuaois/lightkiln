// 源图那一层的让路（从全尺寸的像素算规范层：块之间、缩放之前是渲染的检查点；m = 0 时分块上传再拼）：
// 让过路 ≡ 没让路 ≡ 整张上传，逐字节。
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

  test('② 执行器：非金字塔 frame 上的整层渲染，每个检查点都暂停 ≡ 不暂停（源图那一层分块、块之间让路）', () async {
    final doc = _doc();
    // 不是金字塔某一层的 frame（像污点修复搜索用的）：源图那一层从全尺寸的像素算（比手里的第 1 层细）
    final frame = RasterFrame.covering(_w.toDouble(), _h.toDouble(), 1061, 735);
    var pauses = 0;
    Future<Uint8List> run({required bool yieldEverywhere}) async {
      pauses = 0;
      final r = await DocRenderExecutor(shaders, cache: TileCache(budgetBytes: 256 << 20)).render(
        DocRenderRequest(
          document: doc,
          purpose: DocPurpose.historySnapshot,
          source: CanonicalSource(level, doc.source),
          canonicalFrame: frame,
          pause: yieldEverywhere
              ? () {
                  pauses++;
                  return Future<void>.delayed(const Duration(milliseconds: 1));
                }
              : null,
        ),
      );
      final b = await _bytes(r.image);
      r.image.dispose();
      return b;
    }

    var wholePauses = 0;
    for (final blocks in [false, true]) {
      debugBlockLevel0 = blocks;
      DocRenderExecutor.debugSourceBlock = blocks ? 256 : null;
      final plain = await run(yieldEverywhere: false);
      final yielded = await run(yieldEverywhere: true);
      expect(_diff(yielded, plain), 0, reason: '${blocks ? '分块' : '整张'}上传：暂停过的 ≠ 没暂停的');
      if (!blocks) {
        wholePauses = pauses;
        expect(pauses, greaterThan(1), reason: '检查点要停过');
      } else {
        // 1300×900 按 256 分成 6 × 4 块：块之间多出 23 个检查点
        expect(pauses, greaterThanOrEqualTo(wholePauses + 23), reason: '块之间要停过（整张上传时 $wholePauses 次）');
      }
      if (blocks) {
        // 分块 ≡ 整张上传（上一轮的）
        debugBlockLevel0 = false;
        DocRenderExecutor.debugSourceBlock = null;
        expect(_diff(yielded, await run(yieldEverywhere: false)), 0, reason: '分块上传 ≠ 整张上传');
      }
    }
  });
}
