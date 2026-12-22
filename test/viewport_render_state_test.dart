// 预览区的 tile（ViewportRenderNotifier）：不能把旧参数的结果当成当前结果复用（阶段 3 修过的问题的回归用例），
// 以及 tile 的显示规则。基层、预加载、调度的用例在 viewport_scheduling_test.dart。
//
// 真实调用路径：ProviderContainer 里的 ViewportRenderNotifier，文档走真实的
// renderDocument → debouncedDocument 链，渲染走新管线的 DocRenderExecutor（DocPurpose.viewport，
// 真实 shader、真实修饰工具）。只替换源图和文档本身；要不要 tile 由缩放决定（比基层细的层才画 tile）。
//
// 1. 某一层级的渲染进行中提交新笔画：渲染结束后，当前层级和之前缓存过的其他层级都显示
//    新笔画（阶段 3 之前渲染结束时把旧参数的结果存进去，之后因为「该层级已存在」一直复用）；
// 2. 缩回基层够用的倍数时改参数，2 s 内再放大：不复用旧层级（阶段 3 之前这期间不逐出）；
// 3. 只渲染视口里看得见的 tile，平移后补渲染新露出来的（阶段 6 子步骤 c）；画面上只留可见的 tile，
//    平移回去时从渲染缓存里取，不重新渲染（子步骤 g）；
// 4. 文档变了不逐出（子步骤 g）：旧的 tile 留在画面上，只重画内容变了的 tile，新的一批就绪后一起换；
//    拖滑块途中也照这样跟着画；输出的几何变了才全部逐出。
// 5. 带恢复历史画面的文档：可见的一批到齐时 ≡ 冷渲染，换显示的层也是；实时的一笔照常开会话，提交后
//    ≡ 冷渲染。
//
// 基层固定在 LOD 2（预览边长 400，不按屏幕补），tile 的层是 1 和 0。1、2 里整张图都在视口里、每层不超过
// 2048²，所以每层就是一个 tile (0, 0)；3、4 用测试钩子把 tile 调小。预加载关着（只看可见的 tile 的行为）。

import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/raster_frame.dart';
import 'package:e4pix/core/geometry/view_transform.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/models/lens_correction_params.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/persistence/asset_store.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/hi_res/hi_res_tiles.dart';
import 'package:e4pix/render/tiles/tile_cache.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/state/providers.dart';
import 'helpers/doc_v2_samples.dart' show historyRestoreDocs, strokeOf;
import 'helpers/live_strokes.dart' show placeInto, strokeCommitted, strokePrefix;
import 'helpers/viewport_harness.dart' show pumpFrame, slowRendersTo;

const int kW = 1600, kH = 1200;
const kDisplay = Size(100, 75);

class _Source extends HiResSourceNotifier {
  static ui.Image? image;
  @override
  ui.Image? build() => image;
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
  late bool coarseDefault;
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
    final view = ViewTransform(
      outputSize: Size(out.width.toDouble(), out.height.toDouble()),
      displaySize: kDisplay,
    );
    zoomFor = {};
    for (var z = 0.25; z <= 64; z *= 1.25) {
      zoomFor.putIfAbsent(view.displayLod(zoom: z, dpr: dpr), () => z);
    }
    expect(zoomFor.keys, containsAll([0, 1, 2]));
    ViewportRenderNotifier.debugPrefetch = false;
    // 这里的用例看的是「同一层的 tile 留着、跟着画」：拖滑块时粗一层的做法（Android 上默认开）在
    // viewport_scheduling_test ⑥ 里测
    coarseDefault = ViewportRenderNotifier.dragCoarserTiles;
    ViewportRenderNotifier.dragCoarserTiles = false;
  });
  tearDownAll(() {
    ViewportRenderNotifier.debugPrefetch = true;
    ViewportRenderNotifier.dragCoarserTiles = coarseDefault;
  });

  // 每个用例一个新的 container（新的 HiResRenderNotifier）。不 dispose 旧的：
  // 层级图靠帧回调延迟释放，测试里没有帧
  setUp(() async {
    container = ProviderContainer(
      overrides: [
        hiResSourceProvider.overrideWith(_Source.new),
        previewSourceProvider.overrideWith((ref) => _Source.image),
        renderDocumentProvider.overrideWith((ref) => ref.watch(_testParams)),
      ],
    );
    await container.read(shaderRegistryProvider.future);
    container.listen(viewportRenderProvider, (_, _) {});
    // 基层固定在 LOD 2（1600 / 4 = 400）
    container.read(previewEdgesProvider.notifier).set((idle: 400, dragging: 200, matchScreen: false));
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
      final st = container.read(viewportRenderProvider);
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

  /// 缩回基层够用的倍数（不再需要 tile）
  void zoomOut() => zoomTo(2);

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
    // 层级 1、0 按 p0 渲染并缓存
    container.read(_testParams.notifier).set(p0);
    zoomTo(1);
    await settled(1);
    zoomTo(0);
    await settled(0);
    // 画面上只留当前层级的 tile；层级 1 的在渲染缓存里（内容是 p0）
    expect(container.read(viewportRenderProvider).levels, {0});

    // 层级 0 的渲染要持续一段时间，才能在进行中提交新笔画（GPU 后端上画得快：拖长）
    addTearDown(() => DocRenderExecutor.debugStepDelay = null);
    final renderMs = await slowRendersTo(150, () async => (await direct(p1, 0)).dispose());
    expect(renderMs, greaterThanOrEqualTo(150), reason: '渲染太快（$renderMs ms），测不到竞态');

    // 画笔画 A：马上开始渲染层级 0（文档变化不等去抖）；渲染进行到三分之一时画笔画 B
    container.read(_testParams.notifier).set(p1);
    await Future<void>.delayed(Duration(milliseconds: renderMs ~/ 3));
    container.read(_testParams.notifier).set(p2);

    await expectShows(await settled(0), 0, p2, p1, '当前层级 0');
    zoomTo(1);
    await expectShows(await settled(1), 1, p2, p0, '之前缓存过的层级 1');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('缩回基层够用的倍数时改参数，再放大：不复用旧层级', () async {
    container.read(_testParams.notifier).set(p1);
    zoomTo(1);
    await settled(1);

    // 缩回：tile 还要保留 2 s 才逐出；这期间画笔画 B，再放大
    zoomOut();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(container.read(viewportRenderProvider).tiles, isNotEmpty, reason: '宽限期里留着');
    container.read(_testParams.notifier).set(p2);
    // 不需要 tile 的状态：没有人会来替换它们，旧内容不能盖在基层上
    expect(container.read(viewportRenderProvider).tiles, isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    zoomTo(1);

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

    // 平移到右下：新露出来的 tile 补上；仍然可见的是同一张图；看不见的从画面上拿掉（留在缓存里）
    final pan = Offset(kDisplay.width * 0.8, kDisplay.height * 0.8);
    final second = visibleAt(pan).toSet();
    expect(second.difference(first), isNotEmpty);
    expect(second.intersection(first), isNotEmpty);
    expect(first.difference(second), isNotEmpty);
    container.read(viewportTransformProvider.notifier).set(view(pan));
    final t2 = await settledTiles(level);
    expect(t2.keys.toSet(), second);
    for (final id in first.intersection(second)) {
      expect(identical(t2[id], t1[id]), isTrue, reason: '$id 不应重新渲染');
    }

    // 平移回去：看过的 tile 从缓存里取（不等去抖、不重新渲染），内容相同
    final cache = container.read(renderCacheProvider);
    final hits = cache.hitsOf(CacheKind.finalTile), puts = cache.putsOf(CacheKind.finalTile);
    final back = <TileId, Uint8List>{
      for (final id in first.difference(second)) id: await _rgba(t1[id]!),
    };
    container.read(viewportTransformProvider.notifier).set(view(Offset.zero));
    final t3 = await settledTiles(level);
    expect(t3.keys.toSet(), first);
    expect(cache.hitsOf(CacheKind.finalTile) - hits, first.difference(second).length);
    expect(cache.putsOf(CacheKind.finalTile), puts, reason: '没有重新渲染任何 tile');
    for (final e in back.entries) {
      expect(await _rgba(t3[e.key]!), e.value, reason: '${e.key}');
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  group('文档变了不逐出', () {
    const level = 1;
    setUp(() {
      TileLayer.debugTileEdge = 128;
      TileLayer.debugSingleTileMaxEdge = 256;
      addTearDown(() {
        TileLayer.debugTileEdge = null;
        TileLayer.debugSingleTileMaxEdge = null;
      });
    });

    /// 整张图都在视口里（多个 tile）
    Future<Map<TileId, ui.Image>> showAll(EditDocument p) async {
      container.read(_testParams.notifier).set(p);
      container.read(hiResViewportSizeProvider.notifier).set(kDisplay);
      zoomTo(level);
      return settledTiles(level);
    }

    test('画一笔：旧的 tile 留到新的就绪；只有碰到的 tile 换了图', () async {
      final t1 = await showAll(p1);
      expect(t1.length, greaterThan(4));

      // 记下之后每一次状态：画面上的 tile 一直是齐的
      final seen = <ViewportRenderState>[];
      final sub = container.listen(viewportRenderProvider, (_, next) => seen.add(next));
      addTearDown(sub.close);
      container.read(_testParams.notifier).set(p2);
      expect(container.read(viewportRenderProvider).tiles.keys.toSet(), t1.keys.toSet(), reason: '文档变了不逐出');
      expect(container.read(viewportRenderProvider).complete, isFalse);
      final t2 = await settledTiles(level);
      for (final st in seen) {
        expect(st.tiles.keys.toSet(), t1.keys.toSet(), reason: '中途没有空掉的 tile');
      }
      final swapped = {for (final id in t1.keys) if (!identical(t1[id], t2[id])) id};
      expect(swapped, isNotEmpty);
      expect(swapped.length, lessThan(t1.length), reason: '新的一笔只碰到一部分 tile：$swapped');
      // 换的那一批是一起换的：中途的状态里它们要么全是旧图、要么全是新图
      for (final st in seen) {
        final news = swapped.where((id) => identical(st.tiles[id], t2[id])).length;
        expect(news == 0 || news == swapped.length, isTrue, reason: '新旧参差：$news / ${swapped.length}');
      }
      // 内容：每个 tile 等于按 p2 直接渲染在那里的内容
      final layer = DocRenderExecutor.outputLayer(p2, DocPurpose.viewport, level);
      final whole = await direct(p2, level);
      final wholeBytes = await _rgba(whole);
      for (final e in t2.entries) {
        final r = layer.rectOf(e.key);
        final tb = await _rgba(e.value);
        for (var y = 0; y < r.height; y += 9) {
          for (var x = 0; x < r.width; x += 7) {
            final a = ((r.top + y) * whole.width + r.left + x) * 4, b = (y * r.width + x) * 4;
            expect(tb.sublist(b, b + 4), wholeBytes.sublist(a, a + 4), reason: '${e.key} ($x, $y)');
          }
        }
      }
      whole.dispose();

      // 撤销：回到渲染过的内容，从缓存取
      final cache = container.read(renderCacheProvider);
      final puts = cache.putsOf(CacheKind.finalTile);
      container.read(_testParams.notifier).set(p1);
      final t3 = await settledTiles(level);
      expect(cache.putsOf(CacheKind.finalTile), puts, reason: '撤销不重新渲染');
      for (final id in swapped) {
        expect(await _rgba(t3[id]!), await _rgba(t1[id]!), reason: '$id');
      }
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('拖滑块途中：旧的 tile 留着，跟着画；松手后是最后的值', () async {
      final t1 = await showAll(p1);
      final seen = <ViewportRenderState>[];
      final sub = container.listen(viewportRenderProvider, (_, next) => seen.add(next));
      addTearDown(sub.close);
      EditDocument exposed(double v) => p1.copyWith(develop: p1.develop.copyWith(exposure: v));

      container.read(isUserDraggingSliderProvider.notifier).set(true);
      for (var i = 1; i <= 6; i++) {
        container.read(_testParams.notifier).set(exposed(0.1 * i));
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      container.read(isUserDraggingSliderProvider.notifier).set(false);
      final last = exposed(0.6);
      container.read(_testParams.notifier).set(last);
      final t2 = await settledTiles(level);
      for (final st in seen) {
        expect(st.tiles.keys.toSet(), t1.keys.toSet(), reason: '拖动中没有空掉的 tile');
      }
      final whole = await direct(last, level);
      final layer = DocRenderExecutor.outputLayer(last, DocPurpose.viewport, level);
      final wholeBytes = await _rgba(whole);
      for (final e in t2.entries) {
        final r = layer.rectOf(e.key);
        final tb = await _rgba(e.value);
        final a = ((r.top + 3) * whole.width + r.left + 3) * 4, b = (3 * r.width + 3) * 4;
        expect(tb.sublist(b, b + 4), wholeBytes.sublist(a, a + 4), reason: '${e.key}');
      }
      whole.dispose();
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('带着过时的 tile 缩回去：马上逐出，不等 2 s 的宽限', () async {
      await showAll(p1);
      container.read(_testParams.notifier).set(p2);
      expect(container.read(viewportRenderProvider).tiles, isNotEmpty, reason: '旧的留着等新的');
      zoomOut();
      expect(container.read(viewportRenderProvider).tiles, isEmpty);
      // 内容是当前的时候缩回去：留着（宽限）
      zoomTo(level);
      await settledTiles(level);
      zoomOut();
      expect(container.read(viewportRenderProvider).tiles, isNotEmpty);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('可见区域被 tile 盖住、正在画一批时 coveringBatch 给出这一批（整图预览等它）', () async {
      final n = container.read(viewportRenderProvider.notifier);
      await showAll(p1);
      expect(n.coveringBatch, isNull, reason: '没有在画');
      container.read(_testParams.notifier).set(p2);
      expect(container.read(viewportRenderProvider).complete, isFalse);
      final batch = n.coveringBatch;
      expect(batch, isNotNull, reason: '旧的 tile 盖着，新的一批在画');
      await batch;
      await settledTiles(level);
      expect(n.coveringBatch, isNull);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('输出的几何变了：tile 的位置对不上，立刻全部逐出', () async {
      await showAll(p1);
      final cropped = p1.copyWith(
        geometry: p1.geometry.copyWith(crop: const CropBox(x: 0.1, y: 0.1, width: 0.7, height: 0.7)),
      );
      container.read(_testParams.notifier).set(cropped);
      expect(container.read(viewportRenderProvider).tiles, isEmpty);
      final t = await settledTiles(level);
      expect(t, isNotEmpty);
    }, timeout: const Timeout(Duration(minutes: 3)));
  });

  group('带恢复历史画面', () {
    setUp(() {
      TileLayer.debugTileEdge = 128;
      TileLayer.debugSingleTileMaxEdge = 256;
      addTearDown(() {
        TileLayer.debugTileEdge = null;
        TileLayer.debugSingleTileMaxEdge = null;
      });
    });

    /// 选中 [d] 的输出层 [level] 的缩放
    double zoomOf(EditDocument d, int level) {
      final dpr = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;
      final out = d.chain.outputSize;
      final view = ViewTransform(outputSize: Size(out.width.toDouble(), out.height.toDouble()), displaySize: kDisplay);
      for (var z = 0.25; z <= 64; z *= 1.25) {
        if (view.displayLod(zoom: z, dpr: dpr) == level) return z;
      }
      fail('找不到选中 LOD $level 的缩放');
    }

    Future<Map<TileId, ui.Image>> show(EditDocument d, int level) async {
      container.read(_testParams.notifier).set(d);
      container.read(hiResViewportSizeProvider.notifier).set(kDisplay);
      container.read(zoomScaleProvider.notifier).set(zoomOf(d, level));
      return settledTiles(level);
    }

    /// 每个 tile 与按 [d] 冷渲染的整层在那里逐像素相同
    Future<void> expectCold(Map<TileId, ui.Image> tiles, EditDocument d, int level, String what) async {
      final layer = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, level);
      final whole = await direct(d, level);
      try {
        final wb = await _rgba(whole);
        for (final e in tiles.entries) {
          final r = layer.rectOf(e.key);
          final tb = await _rgba(e.value);
          var differing = 0;
          for (var y = 0; y < r.height; y++) {
            for (var x = 0; x < r.width; x++) {
              final a = ((r.top + y) * whole.width + r.left + x) * 4, b = (y * r.width + x) * 4;
              if (tb[b] != wb[a] || tb[b + 1] != wb[a + 1] || tb[b + 2] != wb[a + 2]) differing++;
            }
          }
          expect(differing, 0, reason: '$what：${e.key}');
        }
      } finally {
        whole.dispose();
      }
    }

    test('可见的一批到齐时 ≡ 冷渲染；换显示的层也是', () async {
      final d = historyRestoreDocs(kW, kH)['restore']!;
      for (final level in [1, 0]) {
        final t = await show(d, level);
        expect(t.length, greaterThan(1));
        await expectCold(t, d, level, 'LOD $level');
      }
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('实时的一笔照常开会话（落笔时现开）；提交后 ≡ 冷渲染', () async {
      final d = historyRestoreDocs(kW, kH)['nested']!;
      const level = 1;
      await show(d, level);
      final n = container.read(viewportRenderProvider.notifier);
      final p = n.liveStart(LiveBrushIntent(placeInto(const NodeId('l_hr_a'), const NodeId('c_hr_a'))));
      final s = strokeOf('s_live', const [Vec2(500, 400), Vec2(700, 520), Vec2(900, 560), Vec2(1100, 600)], radius: 60);
      for (var k = 1; k <= s.points.length; k++) {
        // 像 overlay 那样连同显示坐标交上去（笔迹画在显示坐标里；这里不看画在哪里）
        final part = strokePrefix(s, k);
        const c2d = 0.05;
        n.liveUpdate(
          part,
          display: [for (var j = 0; j < part.points.length; j++) Offset(part.points[j].x * c2d, part.points[j].y * c2d)],
          displayWidth: 2 * part.radius * c2d,
        );
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      for (var i = 0; i < 100 && n.debugLiveSession == null; i++) {
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
      expect(n.debugLiveSession, isNotNull, reason: '有生效的恢复历史画面：照常开会话');
      final fin = strokeCommitted(s);
      n.liveCommit(fin);
      final committed = p.apply(d, fin);
      container.read(_testParams.notifier).set(committed);
      final t = await settledTiles(level);
      for (var i = 0; i < 100 && container.read(viewportRenderProvider).liveTraces.isNotEmpty; i++) {
        await pumpFrame();
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(container.read(viewportRenderProvider).liveTraces, isEmpty, reason: '画面上的文档有了这一笔，笔迹撤掉');
      expect(identical(container.read(viewportRenderProvider).shownDoc, committed), isTrue);
      await expectCold(t, committed, level, '提交后');
    }, timeout: const Timeout(Duration(minutes: 5)));
  });
}
