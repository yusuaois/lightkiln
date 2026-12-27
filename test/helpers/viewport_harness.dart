// Harness for the viewport scheduling tests (ViewportRenderNotifier): drives the real scheduler,
// executor and shaders in a ProviderContainer and replaces only the source image and the document.

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/view_transform.dart';
import 'package:lightkiln/render/graph/gpu_pacer.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/hi_res/hi_res_tiles.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/state/providers.dart';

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

/// Whether the image can be rendered at full size (for a RAW, whether its pixels are attached).
/// `hiResSourceProvider` provides an image only then.
final _hasFullProvider = NotifierProvider<_HasFull, bool>(_HasFull.new);

/// Image handles created and not yet disposed while this listens. Every `ui.Image` handle counts,
/// clones too.
///
/// `traces` records where each handle was created, which is slow; use it to find leaks.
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

  /// Waits up to [ms] milliseconds until no handle is alive.
  ///
  /// Every marker of the pacer reads back a 1×1 image without being awaited. When a later marker
  /// completes first, the earlier ones count as done (`GpuPacer.debugOutstanding` is 0) although
  /// their own readback and the release of the small image come a little later. A real leak never
  /// reaches zero.
  Future<void> settle({int ms = 2000}) async {
    for (var i = 0; i < ms ~/ 5 && _live.isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  /// Lists where the live handles were created (with `traces`): the first frames of each stack that
  /// belong to the app or the test, with equal ones counted together.
  String describe({int frames = 7}) {
    final groups = <String, int>{};
    for (final e in _live.entries) {
      final st = e.value;
      final lines = st == null
          ? const ['(no stack trace recorded)']
          : st.toString().split('\n').where((l) => l.contains('lightkiln') || l.contains('test')).take(frames).map((l) => l.trim());
      final key = '${e.key.width}×${e.key.height}\n    ${lines.join('\n    ')}';
      groups[key] = (groups[key] ?? 0) + 1;
    }
    return [for (final g in groups.entries) '${g.value} × ${g.key}'].join('\n');
  }

  void stop() {
    ui.Image.onCreate = _prevCreate;
    ui.Image.onDispose = _prevDispose;
  }
}

/// Runs one frame, which releases the images the scheduler keeps until after the frame. Tests have
/// no real frames.
///
/// On a device (`LiveTestWidgetsFlutterBinding`) it is needed too: inside an ordinary `test()` the
/// binding's `framesEnabled` is false, so `scheduleFrame()` does nothing and `endOfFrame` never
/// completes. The default frame policy also skips frames outside `pump`, including their post-frame
/// callbacks, so this frame temporarily uses `fullyLive`.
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

/// Slows down later renders with [DocRenderExecutor.debugStepDelay] when [once] (one render) takes
/// less than [minMs] milliseconds, doubling the delay per checkpoint until it takes at least that
/// long. Returns the last measured time. The caller clears the hook at the end.
///
/// Tests that make an edit while a render is running rely on its duration. On a GPU a render can be
/// so short that a fraction of it is below the timer resolution.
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

/// A viewport with a fixed source image, display size and preview edge. The test supplies document,
/// zoom and pan.
class ViewportHarness {
  final ProviderContainer container;

  /// Display size of the picture after BoxFit.contain, in logical pixels. The viewport has the same
  /// size.
  final Size display;

  ViewportHarness._(this.container, this.display);

  /// Creates a viewport.
  ///
  /// [image] is a full-size standard image and also the source of the tiles. [idleEdge] and
  /// [draggingEdge] are the preview edges, [matchScreen] tells whether the base is raised to the
  /// screen resolution, and [attach] whether the main preview is shown, so that the base is drawn.
  /// [overrides] are additional provider overrides, applied after the harness's own.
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
  void setImage(ui.Image? i) => container.read(_imageProvider.notifier).set(i);

  /// Sets whether the full-size pixels have arrived, as for a RAW: [image] is a pyramid level and
  /// the test attaches the pixels to it with `SourcePixels.attach`. Create the harness with
  /// `fullSource: false` and call this after attaching them.
  void setFullSource(bool v) => container.read(_hasFullProvider.notifier).set(v);
  void setDragging(bool v) => container.read(isUserDraggingSliderProvider.notifier).set(v);

  /// Zooms to [zoom] with the point [center] of the picture (0..1 of the whole) in the middle of
  /// the viewport.
  void view(double zoom, [Offset center = const Offset(0.5, 0.5)]) {
    container.read(viewportTransformProvider.notifier).set(_matrix(zoom, center));
    container.read(zoomScaleProvider.notifier).set(zoom);
  }

  /// The child → viewport transform of InteractiveViewer: scale, then translate so that center is
  /// in the middle.
  Matrix4 _matrix(double zoom, Offset center) {
    final cx = center.dx * display.width, cy = center.dy * display.height;
    return Matrix4.identity()
      ..translateByDouble(display.width / 2 - cx * zoom, display.height / 2 - cy * zoom, 0, 1)
      ..scaleByDouble(zoom, zoom, 1, 1);
  }

  /// Output LOD used to display [d] at [zoom], regardless of the base.
  int displayLod(EditDocument d, double zoom) {
    final out = d.chain.outputSize;
    return ViewTransform(
      outputSize: Size(out.width.toDouble(), out.height.toDouble()),
      displaySize: display,
    ).displayLod(zoom: zoom, dpr: dpr);
  }

  /// Tiles of level [lod] visible in the viewport now.
  List<TileId> visible(EditDocument d, int lod) => _visible(d, lod, container.read(viewportTransformProvider));

  /// Tiles of level [lod] that would be visible at [zoom] with [center] in the middle. Does not
  /// move the viewport.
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

  /// Waits until everything is at rest for [stableMs]: the viewport renders nothing and has no work
  /// waiting, the scheduler has no task and the executor no unfinished render. Fails on a timeout.
  ///
  /// Pass [stroking] while a stroke is being painted: the stroke's own task, registered in the
  /// scheduler from pointer down until its promotion is done, is then not counted.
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
          '$what: not at rest within $timeoutMs ms (still busy: ${notifier.debugBusy}; scheduler tasks ${scheduler.debugActiveTasks},'
          ' unfinished renders ${DocRenderExecutor.debugLiveRuns}, pacer markers ${GpuPacer.debugOutstanding};'
          ' scheduler: ${scheduler.debugDescribe})',
        );
      }
      // Report every 5 seconds what it is waiting for: on a device the test's own timeout comes
      // first and hides the message above.
      if (sw.elapsedMilliseconds >= nextReport) {
        nextReport += 5000;
        debugPrint(
          '[quiet $what] ${sw.elapsedMilliseconds} ms: ${notifier.debugBusy}; scheduler: ${scheduler.debugActiveTasks} tasks,'
          ' ${scheduler.debugWaiting} waiting; renders ${DocRenderExecutor.debugLiveRuns}; markers ${GpuPacer.debugOutstanding}',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// Cold render of the whole image, without the cache.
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

  /// Cold render of the mask of [local] (the image behind the mask hint) at output LOD [lod],
  /// without the cache.
  ///
  /// [transient] renders it like the whole-image mask hint during a drag. Pixels then differ with
  /// denoise or a luminance range.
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

  /// Cold render of mask tiles of [local] at output LOD [lod], without the cache.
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

  /// Expects the mask hint on screen to equal the cold render of the mask of [local] in [d], bit
  /// for bit.
  ///
  /// When the view wants tiles and mask tiles are shown, this compares what each visible tile shows
  /// now, where the image of a live stroke covers the tile. Otherwise it compares the whole mask
  /// image at `maskBaseLodFor`, which a live stroke's image replaces, and checks that no mask tile
  /// is shown. The latter applies to the fit view, and to a zoomed-in view while the mask hint is
  /// shown only as a whole image. [via] requires one of the two (`'tiles'` / `'whole'`); without
  /// it, the screen decides.
  Future<void> expectMaskShows(EditDocument d, NodeId local, String where, {String? via}) async {
    final st = state;
    expect(st.maskLocal, local, reason: '$where: the mask hint shown is not that of ${local.value}');
    final baseLod = notifier.baseLodFor(d, dragging: false);
    final lod = displayLod(d, container.read(zoomScaleProvider));
    final byTiles = lod < baseLod && (st.maskTiles.isNotEmpty || st.liveMaskTiles.isNotEmpty);
    if (via != null) expect(byTiles ? 'tiles' : 'whole', via, reason: '$where: the mask hint should be shown via $via');
    if (!byTiles) {
      if (lod < baseLod) {
        expect(notifier.debugMaskWhole || st.liveMask != null, isTrue, reason: '$where: zoomed in without mask tiles, but not in whole-image mode');
      }
      final img = st.liveMask ?? st.maskBase;
      expect(img, isNotNull, reason: '$where: no whole-image mask hint');
      final cold = await coldMask(d, local, ViewportRenderNotifier.maskBaseLodFor(d));
      if (!_same(await pixelsOf(img!), cold)) fail('$where: the whole-image mask hint differs from the cold render');
      return;
    }
    final want = visible(d, lod);
    final cold = await coldMaskTiles(d, local, lod, want);
    for (final id in want) {
      final img = st.liveMaskTiles[id] ?? st.maskTiles[id];
      expect(img, isNotNull, reason: '$where: mask hint tile $id has no image');
      if (!_same(await pixelsOf(img!), cold[id]!)) fail('$where: mask hint tile $id (LOD $lod) differs from the cold render');
    }
  }

  /// Cold render of tiles, without the cache. [transient] renders them like a slider drag, which
  /// changes the pixels when the document denoises.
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

  /// Expects the screen (base and visible tiles) to equal the cold render of the current document,
  /// bit for bit. Call [quiet] first. [where] goes into the failure message.
  Future<void> expectShowsCurrent(String where) async {
    final d = doc!;
    final st = state;
    final baseLod = notifier.baseLodFor(d, dragging: false);
    expect(st.base, isNotNull, reason: '$where: no base');
    expect(identical(st.baseDoc, d), isTrue, reason: '$where: the base does not belong to the current document');
    expect((st.base!.width, st.base!.height), () {
      final l = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, baseLod).bounds;
      return (l.width, l.height);
    }(), reason: '$where: the base does not have the size of LOD $baseLod');
    final base = await pixelsOf(st.base!);
    final coldBase = await coldWhole(d, baseLod);
    if (!_same(base, coldBase)) fail('$where: the base (LOD $baseLod) differs from the cold render');
    final zoom = container.read(zoomScaleProvider);
    final lod = displayLod(d, zoom);
    if (lod >= baseLod) return; // The base is fine enough. Tiles may linger for the grace period; ignore them.
    // Without full-size pixels (a RAW whose pixels have not arrived, `fullSource: false`) there is
    // only the base, also when zoomed in.
    if (container.read(hiResSourceProvider) == null) {
      expect(st.tiles, isEmpty, reason: '$where: there must be no tiles before the full-size pixels arrive');
      return;
    }
    final want = visible(d, lod);
    expect(st.complete, isTrue, reason: '$where: visible tiles are missing');
    expect(st.tiles.keys.toSet(), want.toSet(), reason: '$where: the tiles on screen are not the visible ones (LOD $lod)');
    expect(identical(st.shownDoc, d), isTrue, reason: '$where: shownDoc is not the current document');
    final cold = await coldTiles(d, lod, want);
    for (final id in want) {
      if (!_same(await pixelsOf(st.tiles[id]!), cold[id]!)) fail('$where: tile $id (LOD $lod) differs from the cold render');
    }
  }

  /// Runs frames until the live session has drawn every point handed to it.
  Future<void> liveFrame({int timeoutMs = 60000}) async {
    final sw = Stopwatch()..start();
    do {
      await pumpFrame();
      if (sw.elapsedMilliseconds > timeoutMs) fail('the live session did not finish the frame within $timeoutMs ms (${notifier.debugBusy})');
    } while (!notifier.debugLiveSettled);
  }

  /// Expects the screen while painting to equal the cold render of [d], the document before the
  /// stroke plus the part of the stroke so far, bit for bit.
  ///
  /// Compares what each visible tile shows now (the live image covers the old one) when the view
  /// wants tiles, otherwise the base (replaced by the live image).
  Future<void> expectLiveShows(EditDocument d, String where) async {
    final st = state;
    final baseLod = notifier.baseLodFor(d, dragging: false);
    final lod = displayLod(d, container.read(zoomScaleProvider));
    if (lod >= baseLod) {
      final img = st.liveBase ?? st.base;
      expect(img, isNotNull, reason: '$where: no base');
      if (!_same(await pixelsOf(img!), await coldWhole(d, baseLod))) fail('$where: the base while painting (LOD $baseLod) differs from the cold render');
      return;
    }
    final want = visible(d, lod);
    final cold = await coldTiles(d, lod, want);
    for (final id in want) {
      final img = st.liveTiles[id] ?? st.tiles[id];
      expect(img, isNotNull, reason: '$where: tile $id has no image');
      if (!_same(await pixelsOf(img!), cold[id]!)) fail('$where: tile $id while painting (LOD $lod) differs from the cold render');
    }
  }

  /// Whether two pixel buffers are bit-identical.
  static bool samePixels(Uint8List a, Uint8List b) => _same(a, b);

  static bool _same(Uint8List a, Uint8List b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  bool _gone = false;

  /// Detaches the base, disposes the container (and with it the scheduler and the cache), releases
  /// the images kept until after the frame and waits for the pacer's markers. May be called more
  /// than once.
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
