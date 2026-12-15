// 预览区调度（ViewportRenderNotifier，阶段 6 子步骤 h）的测试夹具：在 ProviderContainer 里驱动真的调度、
// 真的执行器和 shader，只替换源图和文档两个入口。

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/view_transform.dart';
import 'package:e4pix/render/graph/gpu_pacer.dart';
import 'package:e4pix/render/graph/shader_registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';
import 'package:e4pix/render/hi_res/hi_res_tiles.dart';
import 'package:e4pix/render/tiles/tile_id.dart';
import 'package:e4pix/state/providers.dart';

class _Doc extends Notifier<EditDocument?> {
  @override
  EditDocument? build() => null;
  void set(EditDocument? d) => state = d;
}

final _docProvider = NotifierProvider<_Doc, EditDocument?>(_Doc.new);

class _Image extends Notifier<ui.Image?> {
  @override
  ui.Image? build() => null;
  void set(ui.Image? i) => state = i;
}

final _imageProvider = NotifierProvider<_Image, ui.Image?>(_Image.new);

class _HasFull extends Notifier<bool> {
  @override
  bool build() => true;
  void set(bool v) => state = v;
}

/// 这张图能不能渲染全尺寸（RAW：像素挂上了没有；`hiResSourceProvider` 据此给不给图）
final _hasFullProvider = NotifierProvider<_HasFull, bool>(_HasFull.new);

/// 这段时间里建了、还没有释放的图句柄（`ui.Image` 的每个句柄，clone 也算）。[traces]：记下每个句柄是在哪里建的
/// （查泄漏时开，慢）
class LiveImages {
  final _live = Map<ui.Image, StackTrace?>.identity();
  final _prevCreate = ui.Image.onCreate, _prevDispose = ui.Image.onDispose;
  int created = 0;

  LiveImages({bool traces = false}) {
    ui.Image.onCreate = (image) {
      created++;
      _live[image] = traces ? StackTrace.current : null;
    };
    ui.Image.onDispose = _live.remove;
  }

  int get count => _live.length;

  /// 等到没有活着的句柄，最多 [ms] 毫秒。按帧限量的标记各拿着一张 1×1 的图去读回，读回是不等的：后面的标记
  /// 先读完时前面的也算完成了（`GpuPacer.debugOutstanding` 归零），可它们自己的读回、那张小图的释放还要晚一点。
  /// 真机上常见，主机上几乎碰不到。真的泄漏等多久都不会归零
  Future<void> settle({int ms = 2000}) async {
    for (var i = 0; i < ms ~/ 5 && _live.isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  /// 没有释放的句柄各是在哪里建的（[traces] 开着时）：每个句柄取调用栈里属于 app / 测试的前几帧，相同的合并计数
  String describe({int frames = 7}) {
    final groups = <String, int>{};
    for (final e in _live.entries) {
      final st = e.value;
      final lines = st == null
          ? const ['（没有记调用栈）']
          : st.toString().split('\n').where((l) => l.contains('e4pix') || l.contains('test')).take(frames).map((l) => l.trim());
      final key = '${e.key.width}×${e.key.height}\n    ${lines.join('\n    ')}';
      groups[key] = (groups[key] ?? 0) + 1;
    }
    return [for (final g in groups.entries) '${g.value} 个 ${g.key}'].join('\n');
  }

  void stop() {
    ui.Image.onCreate = _prevCreate;
    ui.Image.onDispose = _prevDispose;
  }
}

/// 出一帧：调度里「帧之后再释放」的图在这里真的释放。测试里没有真的帧，手动走一遍。
///
/// 真机上（`LiveTestWidgetsFlutterBinding`）也是手动走：普通的 `test()` 里那个 binding 的 `framesEnabled` 是 false
/// （`scheduleFrame()` 什么都不做），`endOfFrame` 永远等不到——第一次在手机上跑这些用例时，每一个都卡在收尾的这里
/// 直到超时。它默认的帧策略还会跳过不在 `pump` 期间的帧（帧后的回调不执行），所以这一帧临时换成 `fullyLive`
Future<void> pumpFrame() async {
  final b = SchedulerBinding.instance;
  if (b is LiveTestWidgetsFlutterBinding) {
    final policy = b.framePolicy;
    b.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
    try {
      b.handleBeginFrame(null);
      b.handleDrawFrame();
    } finally {
      b.framePolicy = policy;
    }
  } else {
    b.handleBeginFrame(null);
    b.handleDrawFrame();
  }
  await Future<void>.delayed(Duration.zero);
}

/// [once]（一次渲染）不到 [minMs] 毫秒时，用 [DocRenderExecutor.debugStepDelay] 把之后的渲染拖长（每个检查点多等
/// 一下，逐次加倍），直到它不少于 [minMs]；返回最后量到的时间。调用方在收尾时把钩子清掉。
///
/// 「上一笔还没渲染完就来下一笔」这类用例靠渲染持续的时间把修改落在渲染中途：主机的软件光栅化要几百毫秒，
/// 手机 50–120 ms，Windows 的 GPU 上只有二三十毫秒——间隔取它的几分之一时已经小于定时器的精度
Future<int> slowRendersTo(int minMs, Future<void> Function() once) async {
  Future<int> time() async {
    final sw = Stopwatch()..start();
    await once();
    return sw.elapsedMilliseconds;
  }

  var ms = await time();
  for (var d = 4; ms < minMs && d <= 512; d *= 2) {
    DocRenderExecutor.debugStepDelay = () => Future<void>.delayed(Duration(milliseconds: d));
    ms = await time();
  }
  return ms;
}

Future<Uint8List> pixelsOf(ui.Image image) async {
  final bd = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return bd!.buffer.asUint8List();
}

/// 一个预览区：源图、显示尺寸、预览边长固定，文档、缩放、平移由测试给
class ViewportHarness {
  final ProviderContainer container;

  /// 画面按 BoxFit.contain 缩放后的显示尺寸（逻辑像素）；视口同样大
  final Size display;

  ViewportHarness._(this.container, this.display);

  /// [image] 是全尺寸的标准图（也是 tile 的源图）。[idleEdge] / [draggingEdge]：预览边长；[matchScreen]：基层
  /// 要不要按屏幕补。[attach] = 主预览在画面上（画基层）。[overrides]：另外要换掉的 provider（排在夹具自己的后面）
  static Future<ViewportHarness> create({
    required ui.Image image,
    required Size display,
    int idleEdge = 2400,
    int draggingEdge = 800,
    bool matchScreen = false,
    bool attach = true,
    bool fullSource = true,
    List<Override> overrides = const [],
  }) async {
    final c = ProviderContainer(
      overrides: [
        hiResSourceProvider.overrideWith(() => _FullSource()),
        previewSourceProvider.overrideWith((ref) => ref.watch(_imageProvider)),
        renderDocumentProvider.overrideWith((ref) => ref.watch(_docProvider)),
        ...overrides,
      ],
    );
    await c.read(shaderRegistryProvider.future);
    c.read(_imageProvider.notifier).set(image);
    c.read(_hasFullProvider.notifier).set(fullSource);
    c.listen(viewportRenderProvider, (_, _) {});
    c.read(previewEdgesProvider.notifier).set((idle: idleEdge, dragging: draggingEdge, matchScreen: matchScreen));
    c.read(hiResDisplaySizeProvider.notifier).set(display);
    c.read(hiResViewportSizeProvider.notifier).set(display);
    final h = ViewportHarness._(c, display);
    if (attach) h.notifier.attachBase();
    return h;
  }

  ViewportRenderNotifier get notifier => container.read(viewportRenderProvider.notifier);
  ViewportRenderState get state => container.read(viewportRenderProvider);
  RenderScheduler get scheduler => container.read(renderSchedulerProvider);
  ShaderRegistry get shaders => container.read(shaderRegistryProvider).value!;
  EditDocument? get doc => container.read(debouncedDocumentProvider);
  ui.Image get image => container.read(_imageProvider)!;
  double get dpr => ui.PlatformDispatcher.instance.views.first.devicePixelRatio;

  void setDoc(EditDocument d) => container.read(_docProvider.notifier).set(d);
  void setImage(ui.Image i) => container.read(_imageProvider.notifier).set(i);

  /// 全尺寸的像素到了没有（像 RAW 那样：[image] 是金字塔的一层，像素由测试挂到它上面，`SourcePixels.attach`）。
  /// 建的时候给 `fullSource: false`，挂上像素之后叫这个
  void setFullSource(bool v) => container.read(_hasFullProvider.notifier).set(v);
  void setDragging(bool v) => container.read(isUserDraggingSliderProvider.notifier).set(v);

  /// 缩放到 [zoom]，画面上 [center]（相对整幅，0..1）那一点在视口正中
  void view(double zoom, [Offset center = const Offset(0.5, 0.5)]) {
    container.read(viewportTransformProvider.notifier).set(_matrix(zoom, center));
    container.read(zoomScaleProvider.notifier).set(zoom);
  }

  /// InteractiveViewer 的 child → viewport 变换：先缩放再平移，让 center 落在视口中心
  Matrix4 _matrix(double zoom, Offset center) {
    final cx = center.dx * display.width, cy = center.dy * display.height;
    return Matrix4.identity()
      ..translateByDouble(display.width / 2 - cx * zoom, display.height / 2 - cy * zoom, 0, 1)
      ..scaleByDouble(zoom, zoom, 1, 1);
  }

  /// 文档 [d] 在缩放 [zoom] 下显示用的输出 LOD（不考虑基层）
  int displayLod(EditDocument d, double zoom) {
    final out = d.chain.outputSize;
    return ViewTransform(
      outputSize: Size(out.width.toDouble(), out.height.toDouble()),
      displaySize: display,
    ).displayLod(zoom: zoom, dpr: dpr);
  }

  /// 这一刻视口里看得见的 tile（层 [lod]）
  List<TileId> visible(EditDocument d, int lod) => _visible(d, lod, container.read(viewportTransformProvider));

  /// 缩放到 [zoom]、[center] 在视口正中时看得见的 tile（层 [lod]）；不动视口
  List<TileId> visibleAt(EditDocument d, int lod, double zoom, [Offset center = const Offset(0.5, 0.5)]) =>
      _visible(d, lod, _matrix(zoom, center));

  List<TileId> _visible(EditDocument d, int lod, Matrix4 viewer) {
    final out = d.chain.outputSize;
    return visibleTiles(
      layer: DocRenderExecutor.outputLayer(d, DocPurpose.viewport, lod),
      fullOutSize: Size(out.width.toDouble(), out.height.toDouble()),
      displaySize: display,
      viewportSize: display,
      viewerMatrix: viewer,
    );
  }

  /// 全部静止：调度没有在画、没有在等的工作，调度器里没有任务，执行器没有没结束的渲染，而且这样持续了
  /// [stableMs]。超时就失败。[stroking]：一笔正在涂抹中（它从落笔到晋升完一直登记在调度器里：那一个任务不算）
  Future<void> quiet({int stableMs = 200, int timeoutMs = 120000, String what = '', bool stroking = false}) async {
    final sw = Stopwatch()..start();
    var since = -1;
    var nextReport = 5000;
    while (true) {
      final idle =
          notifier.debugIdle &&
          scheduler.debugActiveTasks == (stroking ? 1 : 0) &&
          DocRenderExecutor.debugLiveRuns == 0;
      if (!idle) {
        since = -1;
      } else {
        since = since < 0 ? sw.elapsedMilliseconds : since;
        if (sw.elapsedMilliseconds - since >= stableMs) return;
      }
      if (sw.elapsedMilliseconds > timeoutMs) {
        fail(
          '$what：$timeoutMs ms 内没有静止（还没完的：${notifier.debugBusy}；调度器里的任务 ${scheduler.debugActiveTasks}，'
          '没结束的渲染 ${DocRenderExecutor.debugLiveRuns}，节流器的标记 ${GpuPacer.debugOutstanding}；'
          '调度器：${scheduler.debugDescribe}）',
        );
      }
      // 迟迟静止不下来：每 5 秒说一次卡在哪（真机上用例级的超时先到，看不到上面那条失败信息）
      if (sw.elapsedMilliseconds >= nextReport) {
        nextReport += 5000;
        debugPrint(
          '[quiet $what] ${sw.elapsedMilliseconds} ms：${notifier.debugBusy}；调度器 ${scheduler.debugActiveTasks} 个任务、'
          '${scheduler.debugWaiting} 个在等；渲染 ${DocRenderExecutor.debugLiveRuns}；标记 ${GpuPacer.debugOutstanding}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// 不带缓存的冷渲染：整图
  Future<Uint8List> coldWhole(EditDocument d, int lod, {bool transient = false}) async {
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: d,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(image, d.source),
        outputLod: lod,
        transient: transient,
      ),
    );
    try {
      return await pixelsOf(r.image);
    } finally {
      r.dispose();
    }
  }

  /// 不带缓存的冷渲染：局部调整 [local] 的蒙版（蒙版提示的那一张），输出 LOD [lod]。[transient]：按拖动中的请求
  /// （整图的蒙版提示拖动中这样画；带降噪、明亮度范围时像素不同）
  Future<Uint8List> coldMask(EditDocument d, NodeId local, int lod, {bool transient = false}) async {
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: d,
        purpose: DocPurpose.maskView,
        maskLocal: local,
        source: CanonicalSource(image, d.source),
        outputLod: lod,
        transient: transient,
      ),
    );
    try {
      return await pixelsOf(r.image);
    } finally {
      r.dispose();
    }
  }

  /// 不带缓存的冷渲染：局部调整 [local] 的蒙版的若干 tile（输出 LOD [lod]）
  Future<Map<TileId, Uint8List>> coldMaskTiles(EditDocument d, NodeId local, int lod, Iterable<TileId> ids) async {
    final images = <TileId, ui.Image>{};
    await DocRenderExecutor(shaders).renderTiles(
      DocRenderRequest(
        document: d,
        purpose: DocPurpose.maskView,
        maskLocal: local,
        source: CanonicalSource(image, d.source),
        outputLod: lod,
      ),
      ids,
      (id, img) => images[id] = img,
    );
    final out = <TileId, Uint8List>{};
    for (final e in images.entries) {
      out[e.key] = await pixelsOf(e.value);
      e.value.dispose();
    }
    return out;
  }

  /// 画面上的蒙版提示（7d：视口出的）是不是 [d] 里局部调整 [local] 的蒙版，逐位与冷渲染比较：要 tile、画面上显示的又是
  /// 蒙版 tile 时，比视口里各个 tile 现在显示的那一张（涂抹中的盖住原来的）；否则比整图那一张（`maskBaseLodFor`，涂抹中的
  /// 代替它）——适应窗口时，和放大着而蒙版提示只按整图显示时（7d 第二个会话：拖动中改到了蒙版、这一笔蒙版那一侧的会话按
  /// 整图），后一种还核对这时没有蒙版 tile 在显示。[via]：要求是哪一种（`'tiles'` / `'whole'`；不给时按画面上的）
  Future<void> expectMaskShows(EditDocument d, NodeId local, String where, {String? via}) async {
    final st = state;
    expect(st.maskLocal, local, reason: '$where：显示的不是 ${local.value} 的蒙版提示');
    final baseLod = notifier.baseLodFor(d, dragging: false);
    final lod = displayLod(d, container.read(zoomScaleProvider));
    final byTiles = lod < baseLod && (st.maskTiles.isNotEmpty || st.liveMaskTiles.isNotEmpty);
    if (via != null) expect(byTiles ? 'tiles' : 'whole', via, reason: '$where：蒙版提示应当按 $via 显示');
    if (!byTiles) {
      if (lod < baseLod) {
        expect(notifier.debugMaskWhole || st.liveMask != null, isTrue, reason: '$where：放大着、没有蒙版 tile，却不是只按整图显示');
      }
      final img = st.liveMask ?? st.maskBase;
      expect(img, isNotNull, reason: '$where：没有整图的蒙版提示');
      final cold = await coldMask(d, local, ViewportRenderNotifier.maskBaseLodFor(d));
      if (!_same(await pixelsOf(img!), cold)) fail('$where：整图的蒙版提示与冷渲染不同');
      return;
    }
    final want = visible(d, lod);
    final cold = await coldMaskTiles(d, local, lod, want);
    for (final id in want) {
      final img = st.liveMaskTiles[id] ?? st.maskTiles[id];
      expect(img, isNotNull, reason: '$where：蒙版提示的 tile $id 没有图');
      if (!_same(await pixelsOf(img!), cold[id]!)) fail('$where：蒙版提示的 tile $id（LOD $lod）与冷渲染不同');
    }
  }

  /// 不带缓存的冷渲染：若干 tile。[transient]：按拖滑块途中的请求（带降噪时像素不同）
  Future<Map<TileId, Uint8List>> coldTiles(
    EditDocument d,
    int lod,
    Iterable<TileId> ids, {
    bool transient = false,
  }) async {
    final images = <TileId, ui.Image>{};
    await DocRenderExecutor(shaders).renderTiles(
      DocRenderRequest(
        document: d,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(image, d.source),
        outputLod: lod,
        transient: transient,
      ),
      ids,
      (id, img) => images[id] = img,
    );
    final out = <TileId, Uint8List>{};
    for (final e in images.entries) {
      out[e.key] = await pixelsOf(e.value);
      e.value.dispose();
    }
    return out;
  }

  /// 画面（基层 + 可见的 tile）是不是当前文档的内容，逐位与冷渲染比较。要先 [quiet]。[where] 写进失败信息
  Future<void> expectShowsCurrent(String where) async {
    final d = doc!;
    final st = state;
    final baseLod = notifier.baseLodFor(d, dragging: false);
    expect(st.base, isNotNull, reason: '$where：没有基层');
    expect(identical(st.baseDoc, d), isTrue, reason: '$where：基层不是当前文档的');
    expect((st.base!.width, st.base!.height), () {
      final l = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, baseLod).bounds;
      return (l.width, l.height);
    }(), reason: '$where：基层的尺寸不是 LOD $baseLod');
    final base = await pixelsOf(st.base!);
    final coldBase = await coldWhole(d, baseLod);
    if (!_same(base, coldBase)) fail('$where：基层（LOD $baseLod）与冷渲染不同');
    final zoom = container.read(zoomScaleProvider);
    final lod = displayLod(d, zoom);
    if (lod >= baseLod) return; // 基层够用：tile 可以还留着（宽限期），不看
    // 全尺寸还渲染不了（RAW 的像素没有到，`fullSource: false`）：放大了也只有基层
    if (container.read(hiResSourceProvider) == null) {
      expect(st.tiles, isEmpty, reason: '$where：全尺寸的像素还没有到，不该有 tile');
      return;
    }
    final want = visible(d, lod);
    expect(st.complete, isTrue, reason: '$where：可见的 tile 没有到齐');
    expect(st.tiles.keys.toSet(), want.toSet(), reason: '$where：画面上的 tile 不是可见的那些（LOD $lod）');
    expect(identical(st.shownDoc, d), isTrue, reason: '$where：shownDoc 不是当前文档');
    final cold = await coldTiles(d, lod, want);
    for (final id in want) {
      if (!_same(await pixelsOf(st.tiles[id]!), cold[id]!)) fail('$where：tile $id（LOD $lod）与冷渲染不同');
    }
  }

  /// 走帧，直到实时会话把交上去的点都算进画面（阶段 7b：会话每帧开始时算一次）
  Future<void> liveFrame({int timeoutMs = 60000}) async {
    final sw = Stopwatch()..start();
    do {
      await pumpFrame();
      if (sw.elapsedMilliseconds > timeoutMs) fail('实时会话 $timeoutMs ms 内没有把这一帧算完（${notifier.debugBusy}）');
    } while (!notifier.debugLiveSettled);
  }

  /// 涂抹中的画面是不是 [d]（落笔前的文档放进这一笔到目前为止的那一段）的内容，逐位与冷渲染比较：要 tile 时是视口里
  /// 各个 tile 现在显示的那一张（实时的盖住原来的），否则是基层（实时的那一张代替它）
  Future<void> expectLiveShows(EditDocument d, String where) async {
    final st = state;
    final baseLod = notifier.baseLodFor(d, dragging: false);
    final lod = displayLod(d, container.read(zoomScaleProvider));
    if (lod >= baseLod) {
      final img = st.liveBase ?? st.base;
      expect(img, isNotNull, reason: '$where：没有基层');
      if (!_same(await pixelsOf(img!), await coldWhole(d, baseLod))) fail('$where：涂抹中的基层（LOD $baseLod）与冷渲染不同');
      return;
    }
    final want = visible(d, lod);
    final cold = await coldTiles(d, lod, want);
    for (final id in want) {
      final img = st.liveTiles[id] ?? st.tiles[id];
      expect(img, isNotNull, reason: '$where：tile $id 没有图');
      if (!_same(await pixelsOf(img!), cold[id]!)) fail('$where：涂抹中的 tile $id（LOD $lod）与冷渲染不同');
    }
  }

  /// 两份像素逐位相同
  static bool samePixels(Uint8List a, Uint8List b) => _same(a, b);

  static bool _same(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  bool _gone = false;

  /// 收场：卸下基层、释放 container（调度、缓存跟着释放），把「帧之后再释放」的图放掉，等节流器的标记收完。
  /// 可以重复调用
  Future<void> dispose() async {
    if (_gone) return;
    _gone = true;
    notifier.detachBase();
    container.dispose();
    for (var i = 0; i < 3; i++) {
      await pumpFrame();
    }

    for (var i = 0; i < 400 && GpuPacer.debugOutstanding > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }
}

class _FullSource extends HiResSourceNotifier {
  @override
  ui.Image? build() => ref.watch(_hasFullProvider) ? ref.watch(_imageProvider) : null;
}
