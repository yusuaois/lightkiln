// 高清按需渲染（HiResRenderNotifier）不能把旧参数的结果当成当前结果复用
//
// 真实调用路径：ProviderContainer 里的 HiResRenderNotifier，文档走真实的
// renderDocument → debouncedDocument 链，渲染走新管线的 DocRenderExecutor（DocPurpose.viewport，
// 真实 shader、真实修饰工具）。只替换源图、「是否处于超清」和文档本身三个 provider。
//
// 1. 某一层级的渲染进行中提交新笔画：渲染结束后，当前层级和之前缓存过的其他层级都显示
//    新笔画（以前渲染结束时把旧参数的结果存进去，之后因为「该层级已存在」一直复用）；
// 2. 缩回超清阈值以下时改参数，2 s 内再放大：不复用旧层级（以前这期间不逐出）；
// 3. 只渲染视口里看得见的 tile，平移后补渲染新露出来的（阶段 6 子步骤 c）。
//
// 状态里是 tile（HiResRenderState.tiles）。1、2 里整张图都在视口里、每层不超过 2048²，所以每层
// 就是一个 tile (0, 0)；3 用测试钩子把 tile 调小。

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/persistence/asset_store.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/hi_res/hi_res_pyramid.dart';
import 'package:e4pix/render/hi_res/hi_res_tiles.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/state/providers.dart';

const int kW = 1600, kH = 1200;
const kDisplay = Size(100, 75);

class _Source extends HiResSourceNotifier {
  static ui.Image? image;
  @override
  ui.Image? build() => image;
}

class _Active extends HiResActiveNotifier {
  @override
  bool build() => false;
  void set(bool v) => state = v;
}

class _Params extends Notifier<EditDocument?> {
  @override
  EditDocument? build() => null;
  void set(EditDocument p) => state = p;
}

final _testParams = NotifierProvider<_Params, EditDocument?>(_Params.new);

const _grid = SourceInfo(kW, kH);

Future<ui.Image> _imageFromRgba(Uint8List rgba, int w, int h) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

Future<Uint8List> _rgba(ui.Image img) async =>
    (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer
        .asUint8List();

/// RGB 平均绝对差
Future<double> _diff(ui.Image a, ui.Image b) async {
  expect((a.width, a.height), (b.width, b.height));
  final pa = await _rgba(a), pb = await _rgba(b);
  var s = 0;
  for (var i = 0; i < pa.length; i += 4) {
    s += (pa[i] - pb[i]).abs() +
        (pa[i + 1] - pb[i + 1]).abs() +
        (pa[i + 2] - pb[i + 2]).abs();
  }
  return s / (pa.length / 4 * 3);
}

/// 仿制：把亮块 (0.3, 0.3)（相对源图）复制到暗处的 [target]，一笔一个点（C 像素）
RetouchStroke _clone(Offset target, String id) {
  final t = Vec2(target.dx * kW, target.dy * kH);
  return RetouchStroke(
    stroke: Stroke(
      id: NodeId(id),
      radius: 0.04 * kW,
      hardness: 1,
      points: StrokePoints.fromVecs([t]),
    ),
    toolId: 'clone',
    toolVersion: 1,
    data: OffsetToolData(Vec2(0.3 * kW - t.x, 0.3 * kH - t.y)),
  );
}

EditDocument _withClones(EditDocument d, List<RetouchStroke> s) => d.copyWith(
  retouch: RetouchStack(
    layers: [RetouchLayer(id: const NodeId('r_test'), strokes: s)],
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late ProviderContainer container;
  late EditDocument p0, p1, p2;
  late Map<int, double> zoomFor; // 层级 → 选中该层级的缩放

  setUpAll(() async {
    // 暗灰底 + 仿制源处的亮块
    final px = Uint8List(kW * kH * 4);
    for (var y = 0; y < kH; y++) {
      for (var x = 0; x < kW; x++) {
        final o = (y * kW + x) * 4;
        final bright = (x - 0.3 * kW).abs() < 70 && (y - 0.3 * kH).abs() < 70;
        final v = bright ? 240 : 40 + (x * 7 + y * 3) % 30;
        px[o] = v;
        px[o + 1] = v;
        px[o + 2] = v;
        px[o + 3] = 255;
      }
    }
    _Source.image = await _imageFromRgba(px, kW, kH);

    // 与手测 4a 相同的组合：镜头 + SAM 栅格局部调整（flutter_tester 上新管线渲染一个层级要几秒，
    // 足够在渲染途中提交新笔画）
    const bw = 512, bh = 384;
    final base = Uint8List(bw * bh);
    for (var y = 0; y < bh; y++) {
      for (var x = 0; x < bw ~/ 2; x++) {
        base[y * bw + x] = 255;
      }
    }
    final asset = MaskAsset(base, bw, bh);
    p0 = EditDocument(
      source: _grid,
      geometry: const DocumentGeometry(
        lens: LensCorrectionParams(
          enabled: true,
          distortionEnabled: true,
          distortionK1: 0.1,
        ),
      ),
      locals: [
        LocalAdjustment(
          id: const NodeId('l_sam'),
          components: [
            RasterComponent(
              id: const NodeId('c_sam'),
              asset: AssetRef(asset.id, bw, bh, base),
              frame: RasterFrame.covering(kW.toDouble(), kH.toDouble(), bw, bh),
            ),
          ],
          effect: ParamsEffect(LocalParamValues(const {'exposure': 1.0})),
        ),
      ],
    );
    final a = _clone(const Offset(0.65, 0.3), 's_a');
    final b = _clone(const Offset(0.65, 0.7), 's_bb');
    p1 = _withClones(p0, [a]);
    p2 = _withClones(p0, [a, b]);

    // 按测试环境的 DPR 找出选中每个层级的缩放
    final dpr = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;
    final out = p0.chain.outputSize;
    final full = Size(out.width.toDouble(), out.height.toDouble());
    zoomFor = {};
    for (var z = 0.25; z <= 64; z *= 1.25) {
      zoomFor.putIfAbsent(
        selectPyramidLevel(
          zoom: z,
          devicePixelRatio: dpr,
          displaySize: kDisplay,
          fullOutSize: full,
        ),
        () => z,
      );
    }
    expect(zoomFor.keys, containsAll([1, 2]));
  });

  // 每个用例一个新的 container（新的 HiResRenderNotifier）。不 dispose 旧的：
  // 层级图靠帧回调延迟释放，测试里没有帧
  setUp(() async {
    container = ProviderContainer(
      overrides: [
        hiResSourceProvider.overrideWith(_Source.new),
        hiResActiveProvider.overrideWith(_Active.new),
        renderDocumentProvider.overrideWith((ref) => ref.watch(_testParams)),
      ],
    );
    await container.read(shaderRegistryProvider.future);
    container.listen(hiResRenderProvider, (_, _) {});
    container.read(hiResDisplaySizeProvider.notifier).set(kDisplay);
  });

  Future<ui.Image> direct(EditDocument p, int level) async {
    final r = await DocRenderExecutor(
      container.read(shaderRegistryProvider).value!,
    ).render(
      DocRenderRequest(
        document: p,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(_Source.image!, p.source),
        outputLod: level,
      ),
    );
    return r.image;
  }

  /// 等到层级 [level] 可见的 tile 都渲染完，且 tile 表 0.6 s 不再变化
  Future<Map<TileId, ui.Image>> settledTiles(int level) async {
    var last = '';
    var stable = 0;
    for (var i = 0; i < 600; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final st = container.read(hiResRenderProvider);
      final now = st.tiles.entries
          .map((e) => '${e.key}:${identityHashCode(e.value)}')
          .join(',');
      stable = now == last ? stable + 1 : 0;
      last = now;
      if (stable >= 6 && st.complete && st.levels.contains(level)) {
        return {
          for (final e in st.tiles.entries)
            if (e.key.lod == level) e.key: e.value,
        };
      }
    }
    fail('层级 $level 60 s 内没有渲染完');
  }

  /// 整张图可见、一层一个 tile 时：层级 [level] 的那张图
  Future<ui.Image> settled(int level) async {
    final tiles = await settledTiles(level);
    expect(tiles.keys, [TileId(TileSpace.output, level, 0, 0)]);
    return tiles.values.single;
  }

  void zoomTo(int level) =>
      container.read(zoomScaleProvider.notifier).set(zoomFor[level]!);

  _Active active() => container.read(hiResActiveProvider.notifier) as _Active;

  /// 层级图应当等于按 [want] 直接渲染的结果，并且看得出与 [notWant] 不同（新笔画在）
  Future<void> expectShows(
    ui.Image shown,
    int level,
    EditDocument want,
    EditDocument notWant,
    String what,
  ) async {
    final w = await direct(want, level);
    final n = await direct(notWant, level);
    try {
      expect(await _diff(w, n), greaterThan(0.3), reason: '$what：两份参数的渲染应当不同');
      expect(await _diff(shown, w), lessThan(0.01), reason: '$what：显示的不是当前参数的结果');
    } finally {
      w.dispose();
      n.dispose();
    }
  }

  test('渲染进行中提交新笔画：当前层级和其他已缓存层级都显示新笔画', () async {
    // 层级 2、1 按 p0 渲染并缓存
    container.read(_testParams.notifier).set(p0);
    zoomTo(2);
    active().set(true);
    await settled(2);
    zoomTo(1);
    await settled(1);
    expect(container.read(hiResRenderProvider).levels, containsAll([1, 2]));

    // 层级 1 的渲染要持续一段时间，才能在进行中提交新笔画
    final sw = Stopwatch()..start();
    (await direct(p1, 1)).dispose();
    final renderMs = sw.elapsedMilliseconds;
    expect(renderMs, greaterThan(150), reason: '渲染太快（$renderMs ms），测不到竞态');

    // 画笔画 A：去抖 200 ms 后开始渲染层级 1；渲染进行到三分之一时画笔画 B
    container.read(_testParams.notifier).set(p1);
    await Future<void>.delayed(Duration(milliseconds: 200 + renderMs ~/ 3));
    container.read(_testParams.notifier).set(p2);

    await expectShows(await settled(1), 1, p2, p1, '当前层级 1');
    zoomTo(2);
    await expectShows(await settled(2), 2, p2, p0, '之前缓存过的层级 2');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('缩回超清阈值以下时改参数，再放大：不复用旧层级', () async {
    container.read(_testParams.notifier).set(p1);
    zoomTo(1);
    active().set(true);
    await settled(1);

    // 缩回：层级还要保留 2 s 才逐出；这期间画笔画 B，再放大
    active().set(false);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    container.read(_testParams.notifier).set(p2);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    active().set(true);

    await expectShows(await settled(1), 1, p2, p1, '层级 1');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('只渲染视口里看得见的 tile；平移后补渲染新露出来的，已有的留着', () async {
    TileLayer.debugTileEdge = 128;
    TileLayer.debugSingleTileMaxEdge = 256;
    addTearDown(() {
      TileLayer.debugTileEdge = null;
      TileLayer.debugSingleTileMaxEdge = null;
    });
    const level = 1;
    final out = p0.chain.outputSize;
    final full = Size(out.width.toDouble(), out.height.toDouble());
    final layer = DocRenderExecutor.outputLayer(p0, DocPurpose.viewport, level);
    expect(layer.isSingle, isFalse);

    // 视口 = 显示区域那么大，放大 3 倍看左上角：只看得见一部分 tile
    Matrix4 view(Offset pan) => Matrix4.identity()
      ..translateByDouble(-pan.dx, -pan.dy, 0, 1)
      ..scaleByDouble(3, 3, 1, 1);
    List<TileId> visibleAt(Offset pan) => visibleTiles(
      layer: layer,
      fullOutSize: full,
      displaySize: kDisplay,
      viewportSize: kDisplay,
      viewerMatrix: view(pan),
    );
    final first = visibleAt(Offset.zero).toSet();
    expect(first, isNotEmpty);
    expect(first.length, lessThan(layer.tiles.length), reason: '应当只看得见一部分');

    container.read(_testParams.notifier).set(p0);
    container.read(hiResViewportSizeProvider.notifier).set(kDisplay);
    container.read(viewportTransformProvider.notifier).set(view(Offset.zero));
    zoomTo(level);
    active().set(true);
    final t1 = await settledTiles(level);
    expect(t1.keys.toSet(), first, reason: '只渲染看得见的 tile');

    // 每个 tile 等于整图渲染在那里的内容
    final whole = await direct(p0, level);
    final wholeBytes = await _rgba(whole);
    for (final e in t1.entries) {
      final r = layer.rectOf(e.key);
      final tb = await _rgba(e.value);
      expect((e.value.width, e.value.height), (r.width, r.height));
      for (var y = 0; y < r.height; y += 7) {
        for (var x = 0; x < r.width; x += 5) {
          final a = ((r.top + y) * whole.width + r.left + x) * 4, b = (y * r.width + x) * 4;
          expect(tb.sublist(b, b + 4), wholeBytes.sublist(a, a + 4), reason: '${e.key} ($x, $y)');
        }
      }
    }
    whole.dispose();

    // 平移到右下：新露出来的 tile 补上，原来的还在（同一张图）
    final pan = Offset(kDisplay.width * 2, kDisplay.height * 2);
    final second = visibleAt(pan).toSet();
    expect(second.difference(first), isNotEmpty);
    container.read(viewportTransformProvider.notifier).set(view(pan));
    final t2 = await settledTiles(level);
    expect(t2.keys.toSet(), first.union(second));
    for (final id in first) {
      expect(identical(t2[id], t1[id]), isTrue, reason: '$id 不应重新渲染');
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
