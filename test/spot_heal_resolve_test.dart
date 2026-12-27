// Sources of spot heal: search and write-back, with the real `DocumentNotifier`,
// `SpotHealResolver`, executor and search.
//
// A spot heal stroke without a source is skipped when rendering, so a lost write-back would leave a
// stroke that is never visible.
//
// - A transaction is open when the search returns: the source is written after the commit, and also
//   after a rollback. In a read-only document it is kept and written once that ends.
// - The stroke is undone during the search: the result is dropped and the document unchanged. After
//   a redo it is resolved again.
// - A document with an unresolved stroke is written to a sidecar and read again (app closed during
//   the search): it is resolved, written back and saved after opening.
// - Exporting a document with unresolved strokes is bit-identical to exporting the resolved
//   document.
// - No suitable source: one notice. The stroke is gone from the document and from every history
//   entry, and another edit made during the search stays and can be undone and redone.
// - Three strokes in a row are resolved in painting order, each searching on top of the earlier
//   results.
// - Changing to another photo during the search and back loses nothing, also for a wide-range photo
//   whose image has released its pixels by then.
// - Rendering: a document with an unresolved stroke equals the document without it, with the same
//   keys. After resolving, rendering with the cache left by the search is bit-identical to a cold
//   render (base layer and tiles). The history entry that added the stroke has the source too, so
//   an undo back to it needs no search.
// - While a search is paused at a checkpoint, another render on the same executor and cache
//   finishes (same document with another exposure). The search then goes on and chooses the same
//   source as without the interruption.
//
// For the write-back after the overlay is unmounted see `retouch_live_stroke_test`.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/persistence/codec_v2/sidecar_v2_io.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/source_pixels.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

import 'helpers/doc_v2_samples.dart';
import 'helpers/render_helpers.dart';
import 'helpers/wide_samples.dart';

const _w = 480, _h = 360;

/// null: the image does not belong to the current photo yet.
class _Grid extends Notifier<SourceInfo?> {
  @override
  SourceInfo? build() => sourceOf(_w, _h);
  void set(SourceInfo? v) => state = v;
}

final _gridProvider = NotifierProvider<_Grid, SourceInfo?>(_Grid.new);

class _Image extends Notifier<ui.Image?> {
  @override
  ui.Image? build() => null;
  void set(ui.Image? v) => state = v;
}

final _imageProvider = NotifierProvider<_Image, ui.Image?>(_Image.new);

Future<Uint8List> _bytes(ui.Image img) async =>
    (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List();

RetouchStroke _spot(String id, List<Vec2> pts, {double radius = 6}) => RetouchStroke(
  stroke: strokeOf(id, pts, radius: radius, hardness: 0.6),
  toolId: 'spotHeal',
  toolVersion: 1,
  data: SpotHealData.pending,
);

EditDocument Function(EditDocument) _exposure(double v) =>
    (d) => d.copyWith(develop: d.develop.copyWith(exposure: v));

void main() {
  late ShaderRegistry shaders;
  late ui.Image image, small;
  late ProviderContainer c;
  late Directory dir;
  late StreamSubscription<EditNotice> noticeSub;
  final notices = <EditNoticeKind>[];
  final searched = <(NodeId, Vec2?)>[];
  Completer<void>? gate;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    image = await photoLikeSource(_w, _h, seed: 5, sensorNoise: 3);
    small = await photoLikeSource(64, 48, seed: 7, sensorNoise: 3);
  });

  tearDownAll(() {
    image.dispose();
    small.dispose();
  });

  ProviderContainer container({bool sidecar = false}) {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': sidecar});
    final container = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith(
          (ref) => ref.watch(activeShotPathProvider) == null ? null : ref.watch(_gridProvider),
        ),
        previewSourceProvider.overrideWith((ref) => ref.watch(_imageProvider)),
        shaderRegistryProvider.overrideWith((ref) => shaders),
      ],
    );
    container.listen(documentProvider, (_, _) {});
    container.listen(spotHealResolverProvider, (_, _) {});
    final r = container.read(spotHealResolverProvider.notifier);
    r.debugOnSearched = (id, o) => searched.add((id, o));
    r.debugBeforeSearch = (_) => gate?.future ?? Future.value();
    return container;
  }

  setUp(() async {
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => sourceOf(_w, _h);
    dir = Directory.systemTemp.createTempSync('lightkiln_spot_');
    notices.clear();
    searched.clear();
    gate = null;
    noticeSub = EditNotices.stream.listen((n) => notices.add(n.kind));
    c = container();
    await c.read(shaderRegistryProvider.future);
  });

  tearDown(() async {
    if (gate != null && !gate!.isCompleted) gate!.complete();
    await noticeSub.cancel();
    c.dispose();
    SourceProbe.debugOverride = null;
    // Background work that the app does not wait for (preloading LUTs on a photo change) may still
    // create folders, so wait a little before deleting.
    await Future<void>.delayed(const Duration(milliseconds: 50));
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException catch (_) {}
  });

  DocumentNotifier docs() => c.read(documentProvider.notifier);
  DocumentState st() => c.read(documentProvider);
  EditDocument doc() => st().doc!;
  SpotHealResolveState rs() => c.read(spotHealResolverProvider);

  Future<String> open(String name, {ui.Image? img}) async {
    final path = p.join(dir.path, name);
    File(path).writeAsBytesSync([0, 1, 2, 3]);
    await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(path)!);
    c.read(_imageProvider.notifier).set(img ?? image);
    await Future<void>.delayed(Duration.zero);
    expect(st().path, path);
    if (st().doc == null) docs().applyLoaded(EditDocument(source: c.read(_gridProvider)!));
    return path;
  }

  Future<void> until(bool Function() done, {int seconds = 30, String? what}) async {
    final sw = Stopwatch()..start();
    while (!done()) {
      if (sw.elapsed.inSeconds >= seconds) fail('waited $seconds s: ${what ?? 'the condition was not met'}');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  /// Lets microtasks and zero-delay events run, since there is one step between the search result
  /// and the write-back.
  Future<void> settle() async {
    for (var i = 0; i < 4; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  SpotHealData dataOf(EditDocument d, String id) =>
      d.retouchStrokes.firstWhere((s) => s.id == NodeId(id)).data as SpotHealData;
  bool has(EditDocument d, String id) => d.retouchStrokes.any((s) => s.id == NodeId(id));
  bool resolved(String id) => has(doc(), id) && !dataOf(doc(), id).isPending;

  void draw(RetouchStroke s) => docs().apply((d) => d.appendRetouchStroke(s), labelKeys: const ['spotHealTitle']);

  test('one stroke: finds the source and writes it to the current document and to the history entry that added it, without another entry', () async {
    await open('a.jpg');
    draw(_spot('s_1', const [Vec2(240, 180), Vec2(250, 186)]));
    expect(dataOf(doc(), 's_1').isPending, isTrue);
    final entries = st().history.length;
    await until(() => resolved('s_1'), what: 'source written back');
    expect(searched, hasLength(1));
    expect(dataOf(doc(), 's_1').offset, searched.single.$2);
    expect(st().history.length, entries);
    expect(identical(st().history[st().index].doc, doc()), isTrue);
    expect(notices, isEmpty);
    await settle();
    expect(rs().idle, isTrue);
    // Undo and redo: the redone stroke has the source, without another search.
    docs().undo();
    expect(has(doc(), 's_1'), isFalse);
    docs().redo();
    expect(resolved('s_1'), isTrue);
    await settle();
    expect(searched, hasLength(1));
  });

  group('the document cannot be written when the search returns', () {
    for (final end in ['commit', 'discard']) {
      test('transaction open (slider being dragged): the source is written after the $end', () async {
        await open('a.jpg');
        gate = Completer<void>();
        draw(_spot('s_1', const [Vec2(240, 180)]));
        await settle();
        docs().begin(labelKeys: const ['exposure']);
        docs().preview(_exposure(0.7));
        gate!.complete();
        await until(() => searched.isNotEmpty, what: 'search returned');
        await settle();
        expect(searched.single.$2, isNotNull);
        expect(st().inTransaction, isTrue);
        expect(dataOf(doc(), 's_1').isPending, isTrue, reason: 'transaction open: not writable yet');
        expect(rs().waiting, 1, reason: 'the result is kept');
        end == 'commit' ? docs().commit() : docs().cancel();
        await settle();
        expect(resolved('s_1'), isTrue, reason: 'written after the transaction ended');
        expect(dataOf(doc(), 's_1').offset, searched.single.$2);
        expect(doc().develop.exposure, end == 'commit' ? 0.7 : 0.0);
        expect(rs().idle, isTrue);
        // Every history entry with this stroke has the source.
        for (final e in st().history) {
          if (has(e.doc, 's_1')) expect(dataOf(e.doc, 's_1').isPending, isFalse);
        }
        expect(searched, hasLength(1), reason: 'searched only once');
      });
    }

    test('read-only (the recorded grid does not match this photo): written once that ends', () async {
      await open('a.jpg');
      gate = Completer<void>();
      draw(_spot('s_1', const [Vec2(240, 180)]));
      await settle();
      c.read(_gridProvider.notifier).set(sourceOf(_w * 2, _h * 2));
      await settle();
      expect(st().readOnly, isTrue);
      gate!.complete();
      await until(() => searched.isNotEmpty, what: 'search returned');
      await settle();
      expect(dataOf(doc(), 's_1').isPending, isTrue, reason: 'read-only: not writable yet');
      expect(rs().waiting, 1);
      c.read(_gridProvider.notifier).set(sourceOf(_w, _h));
      await settle();
      expect(st().readOnly, isFalse);
      expect(resolved('s_1'), isTrue);
      expect(dataOf(doc(), 's_1').offset, searched.single.$2);
    });
  });

  test('the stroke is undone during the search: the result is dropped and the document unchanged; after a redo it is resolved again', () async {
    await open('a.jpg');
    gate = Completer<void>();
    draw(_spot('s_1', const [Vec2(240, 180)]));
    await settle();
    docs().undo();
    final undone = doc();
    expect(has(undone, 's_1'), isFalse);
    gate!.complete();
    await until(() => searched.isNotEmpty, what: 'search returned');
    await settle();
    expect(identical(doc(), undone), isTrue, reason: 'document unchanged after the undo');
    expect(rs().idle, isTrue, reason: 'the result was dropped');
    expect(dataOf(st().history.last.doc, 's_1').isPending, isTrue);
    docs().redo();
    await until(() => resolved('s_1'), what: 'resolved again after the redo');
    expect(searched, hasLength(2));
    expect(searched[1].$2, searched[0].$2);
  });

  test('a document with an unresolved stroke is saved and opened again: it is resolved, written back and saved', () async {
    c.dispose();
    c = container(sidecar: true);
    await c.read(shaderRegistryProvider.future);
    final path = await open('a.jpg');
    // The search never returns (app closed during the search).
    gate = Completer<void>();
    draw(_spot('s_1', const [Vec2(240, 180), Vec2(246, 188)]));
    await c.read(sidecarSyncProvider.notifier).settle();
    final sidecar = File(SidecarV2Io.sidecarPath(path));
    expect(sidecar.existsSync(), isTrue);
    expect(sidecar.readAsStringSync(), contains('"pending"'));
    c.dispose();
    gate = null;
    searched.clear();

    c = container(sidecar: true);
    await c.read(shaderRegistryProvider.future);
    await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(path)!);
    c.read(_imageProvider.notifier).set(image);
    await until(() => st().doc != null && has(doc(), 's_1'), what: 'sidecar read back');
    await until(() => resolved('s_1'), what: 'resolved after opening');
    expect(searched, hasLength(1));
    await c.read(sidecarSyncProvider.notifier).settle();
    expect(sidecar.readAsStringSync(), isNot(contains('"pending"')));
    expect(sidecar.readAsStringSync(), contains('"resolved"'));
  });

  test('exporting a document with unresolved strokes is bit-identical to exporting the resolved document', () async {
    final src = sourceOf(_w, _h);
    final pendingDoc = EditDocument(
      source: src,
      develop: const DevelopParams(exposure: 0.3),
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r'),
            strokes: [
              _spot('s_1', const [Vec2(200, 150), Vec2(212, 160)]),
              _spot('s_2', const [Vec2(206, 156)], radius: 9),
              _spot('s_3', const [Vec2(330, 240)], radius: 4),
            ],
          ),
        ],
      ),
    );
    final source = CanonicalSource(image, src);
    final res = await DocRenderExecutor(shaders).resolvePendingSpotHeals(pendingDoc, source);
    expect(res.notFound, isEmpty);
    expect(res.document.retouchStrokes.every((s) => !(s.data as SpotHealData).isPending), isTrue);
    final a = await Exporter.renderPixels(shaders: shaders, document: pendingDoc, source: source);
    final b = await Exporter.renderPixels(shaders: shaders, document: res.document, source: source);
    final none = await Exporter.renderPixels(
      shaders: shaders,
      document: pendingDoc.copyWith(retouch: const RetouchStack()),
      source: source,
    );
    try {
      // ignore: invalid_use_of_visible_for_testing_member
      expect(Exporter.debugLastUnresolvedSpotHeals, 0);
      final pa = a.pixels.bytes, pb = b.pixels.bytes, pn = none.pixels.bytes;
      var diff = 0, effect = 0;
      for (var i = 0; i < pa.length; i++) {
        if (pa[i] != pb[i]) diff++;
        if (pa[i] != pn[i]) effect++;
      }
      expect(diff, 0, reason: 'the exports of the unresolved and the resolved document differ in $diff bytes');
      expect(effect, greaterThan(100), reason: 'these strokes were not skipped');
    } finally {
      a.pixels.dispose();
      b.pixels.dispose();
      none.pixels.dispose();
    }
  });

  test('no suitable source: one notice, the stroke is removed from the document and every history entry, and another edit made meanwhile stays', () async {
    // A spot heal stroke that nearly fills a tiny image: no candidate position fits.
    SourceProbe.debugOverride = (_) async => sourceOf(64, 48);
    c.read(_gridProvider.notifier).set(sourceOf(64, 48));
    await open('tiny.jpg', img: small);
    expect(doc().source.width, 64);
    docs().apply(_exposure(0.2), labelKeys: const ['exposure']);
    gate = Completer<void>();
    draw(_spot('s_1', const [Vec2(10, 24), Vec2(54, 24)], radius: 14));
    expect(doc().retouch.layers, hasLength(1));
    await settle();
    // During the search: change the exposure and paint a clone stroke.
    docs().apply(_exposure(0.9), labelKeys: const ['exposure']);
    docs().apply(
      (d) => d.appendRetouchStroke(
        RetouchStroke(
          stroke: strokeOf('s_c1', const [Vec2(20, 20)], radius: 3),
          toolId: 'clone',
          toolVersion: 1,
          data: const OffsetToolData(Vec2(8, 4)),
        ),
      ),
      labelKeys: const ['cloneTitle'],
    );
    final before = st().history.length;
    gate!.complete();
    await until(() => searched.isNotEmpty, what: 'search returned');
    expect(searched.single.$2, isNull);
    await settle();
    expect(notices, [EditNoticeKind.spotHealNoSource]);
    expect(has(doc(), 's_1'), isFalse);
    expect(has(doc(), 's_c1'), isTrue);
    expect(doc().develop.exposure, 0.9);
    for (final e in st().history) {
      expect(has(e.doc, 's_1'), isFalse, reason: 'the invalid stroke does not stay in the history');
    }
    expect(st().history.length, before - 1, reason: 'the history entry that added the stroke is gone');
    expect(st().index, st().history.length - 1);
    // The other edits can be undone and redone: clone ← exposure 0.9 ← exposure 0.2 ← opening.
    docs().undo();
    expect(has(doc(), 's_c1'), isFalse);
    expect(doc().develop.exposure, 0.9);
    docs().undo();
    expect(doc().develop.exposure, 0.2);
    expect(doc().retouch.layers, isEmpty, reason: 'the layer created with the stroke is gone too');
    docs().undo();
    expect(doc().develop.exposure, 0.0);
    docs().redo();
    docs().redo();
    docs().redo();
    expect(has(doc(), 's_c1'), isTrue);
    expect(doc().develop.exposure, 0.9);
    await settle();
    expect(notices, hasLength(1), reason: 'only one notice');
    expect(rs().idle, isTrue);
  });

  test('three strokes in a row are resolved in painting order, each searching on top of the earlier results', () async {
    await open('a.jpg');
    gate = Completer<void>();
    draw(_spot('s_1', const [Vec2(200, 150), Vec2(212, 160)]));
    draw(_spot('s_2', const [Vec2(206, 156)], radius: 9));
    draw(_spot('s_3', const [Vec2(330, 240)], radius: 4));
    gate!.complete();
    await until(() => resolved('s_1') && resolved('s_2') && resolved('s_3'), what: 'all three resolved');
    expect([for (final s in searched) s.$1.value], ['s_1', 's_2', 's_3']);
    // The same result as resolving them one by one in document order.
    final pendingDoc = doc().copyWith(
      retouch: RetouchStack(
        layers: [
          for (final l in doc().retouch.layers)
            l.copyWith(
              strokes: [
                for (final s in l.strokes)
                  if (s is RetouchStroke)
                    RetouchStroke(stroke: s.stroke, toolId: s.toolId, toolVersion: s.toolVersion, data: SpotHealData.pending)
                  else
                    s,
              ],
            ),
        ],
      ),
    );
    final want = await DocRenderExecutor(shaders).resolvePendingSpotHeals(pendingDoc, CanonicalSource(image, doc().source));
    for (final id in ['s_1', 's_2', 's_3']) {
      expect(dataOf(doc(), id).offset, dataOf(want.document, id).offset, reason: id);
    }
    // In the history entry of each stroke, all strokes up to that step have a source.
    for (final e in st().history) {
      for (final s in e.doc.retouchStrokes) {
        expect((s.data as SpotHealData).isPending, isFalse);
      }
    }
  });

  test('changing to another photo during the search and back loses nothing', () async {
    final a = await open('a.jpg');
    gate = Completer<void>();
    draw(_spot('s_1', const [Vec2(240, 180)]));
    await settle();
    await open('b.jpg');
    expect(st().path, isNot(a));
    gate!.complete();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await settle();
    // The document of the other photo did not get a foreign source.
    expect(doc().retouchStrokes, isEmpty);
    c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(a)!);
    await settle();
    expect(st().path, a);
    expect(has(doc(), 's_1'), isTrue);
    await until(() => resolved('s_1'), what: 'resolved after changing back');
  });

  test('away and back while the image is still the previous one: it is not searched, only the image of this photo is', () async {
    final a = await open('a.jpg', img: small);
    final b = await open('b.jpg');
    final sources = <ui.Image?>[];
    c.read(spotHealResolverProvider.notifier).debugBeforeSearch = (_) async => sources.add(c.read(previewSourceProvider));
    void select(String path) => c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(path)!);
    c.read(_imageProvider.notifier).set(null);
    draw(_spot('s_1', const [Vec2(240, 180)]));
    await settle();
    expect(sources, isEmpty);

    select(a);
    c.read(_imageProvider.notifier).set(small);
    await settle();
    c.read(_gridProvider.notifier).set(null);
    select(b);
    await settle();
    expect(dataOf(doc(), 's_1').isPending, isTrue);
    expect(sources, isEmpty);

    c.read(_gridProvider.notifier).set(sourceOf(_w, _h));
    c.read(_imageProvider.notifier).set(image);
    await until(() => resolved('s_1'), what: 'source written back');
    expect(sources, [same(image)]);
  });

  test('wide-range photo, away and right back: the image at hand has released its pixels, so the search waits until it is decoded again', () async {
    SourceProbe.debugOverride = (_) async => wideSourceOf(_w, _h);
    c.read(_gridProvider.notifier).set(wideSourceOf(_w, _h));
    final bytes = widened(await bytesOf(image), _w, _h);
    final old = await wideShown(shaders, bytes, _w, _h);
    SourcePixels.of(old)!.release();
    await open('a.dng', img: old);
    gate = Completer<void>();
    draw(_spot('s_1', const [Vec2(240, 180)]));
    await until(() => rs().searching != null, what: 'search starts');
    gate!.complete();
    await until(() => rs().searching == null, seconds: 5, what: 'no pixels: this search is dropped');
    expect(dataOf(doc(), 's_1').isPending, isTrue);
    final decoded = await wideShown(shaders, bytes, _w, _h);
    c.read(_imageProvider.notifier).set(decoded);
    await until(() => resolved('s_1'), seconds: 10, what: 'source written back');
    expect(searched.single.$2, isNotNull);
    c.read(_imageProvider.notifier).set(null);
    SourcePixels.of(decoded)!.release();
    old.dispose();
    decoded.dispose();
  });

  test('while the search is paused at a checkpoint, a render with another exposure on the same cache finishes; the search then goes on and chooses the same source', () async {
    final src = sourceOf(_w, _h);
    final spot = _spot('s_1', const [Vec2(240, 180), Vec2(252, 186)]);
    final d = EditDocument(
      source: src,
      retouch: RetouchStack(layers: [RetouchLayer(id: const NodeId('r'), strokes: [spot])]),
    );
    final source = CanonicalSource(image, src);
    final want = await DocRenderExecutor(shaders).searchSpotHeal(d, spot.id, source);
    expect(want, isNotNull);
    final ex = DocRenderExecutor(shaders, cache: c.read(renderCacheProvider));
    final gate = Completer<void>();
    var paused = 0;
    var searchDone = false;
    final search = ex.searchSpotHeal(
      d,
      spot.id,
      source,
      pause: () {
        if (gate.isCompleted) return null;
        paused++;
        return gate.future;
      },
    )..then((_) => searchDone = true);
    await until(() => paused > 0, what: 'search paused at a checkpoint');
    final graded = d.copyWith(develop: d.develop.copyWith(exposure: 0.6));
    final r = await ex.render(
      DocRenderRequest(document: graded, purpose: DocPurpose.viewport, source: source, outputLod: 0),
    );
    r.dispose();
    expect(searchDone, isFalse, reason: 'the search is still paused when the render is done');
    gate.complete();
    expect(await search, want, reason: 'the interrupted search chose another source');
  });

  test('rendering: an unresolved stroke counts as absent; after resolving, rendering with the cache equals a cold render (base layer and tiles)', () async {
    await open('a.jpg');
    gate = Completer<void>();
    docs().apply(_exposure(0.4), labelKeys: const ['exposure']);
    final without = doc();
    draw(_spot('s_1', const [Vec2(240, 180), Vec2(252, 186)]));
    final pendingDoc = doc();
    final source = CanonicalSource(image, pendingDoc.source);
    DocRenderRequest req(EditDocument d) =>
        DocRenderRequest(document: d, purpose: DocPurpose.viewport, source: source, outputLod: 0);
    Future<Uint8List> render(DocRenderExecutor ex, EditDocument d) async {
      final r = await ex.render(req(d));
      try {
        return await _bytes(r.image);
      } finally {
        r.dispose();
      }
    }

    Future<Map<TileId, Uint8List>> tiles(DocRenderExecutor ex, EditDocument d) async {
      final layer = TileLayer.output(d.chain.outputSize, 0);
      final out = <TileId, Future<Uint8List>>{};
      await ex.renderTiles(req(d), layer.tiles, (id, img) {
        out[id] = _bytes(img).whenComplete(img.dispose);
      });
      return {for (final e in out.entries) e.key: await e.value};
    }

    // Unresolved stroke: keys and pixels equal those of the document without it.
    final cold = DocRenderExecutor(shaders);
    // ignore: invalid_use_of_visible_for_testing_member
    expect(cold.debugKeys(req(pendingDoc)), cold.debugKeys(req(without)));
    expect(await render(cold, pendingDoc), await render(cold, without));

    gate!.complete();
    await until(() => resolved('s_1'), what: 'source written back');
    final resolvedDoc = doc();
    final cached = DocRenderExecutor(shaders, cache: c.read(renderCacheProvider));
    final base = await render(cached, resolvedDoc);
    final ref = await render(DocRenderExecutor(shaders), resolvedDoc);
    expect(base, ref, reason: 'after resolving, rendering with the cache left by the search differs from a cold render');
    expect(base, isNot(await render(cold, without)), reason: 'the stroke is visible');
    final tc = await tiles(cached, resolvedDoc), tr = await tiles(DocRenderExecutor(shaders), resolvedDoc);
    expect(tc.keys.toSet(), tr.keys.toSet());
    for (final id in tr.keys) {
      expect(tc[id], tr[id], reason: 'tile $id');
    }
  });
}
