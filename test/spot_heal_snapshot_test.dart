// Unresolved spot heal strokes in history snapshots (`doc.snapshots`, used by the history brush and
// by history restore). A snapshot records the document at a moment when the stroke was painted but
// its source was still being searched, so the source must reach the snapshot too.
//
// Rules:
// - A stroke (one id) has only one result: the offset that was found, or its removal. It is written
//   to every place with the stroke in the document and in every history entry (`d.retouch` and the
//   `retouch` of every snapshot).
// - No stroke stays pending forever. One that remains only in a snapshot is searched on the state
//   of that snapshot, with the result written to every place with its id.
// - Pending strokes in snapshots are also resolved before an export and when a document is opened
//   again.
//
// Cases:
// - The search is running when the snapshot is taken: the snapshot gets the source, and history
//   brush strokes that use it show the healed area.
// - Nothing found: also removed from the snapshot, with only one notice.
// - After its layer is deleted the stroke remains only in a snapshot, or it was only there from the
//   start: searched on the state of the snapshot and written back.
// - Undone before the search returns and redone later: the snapshot in the redone entry has the
//   source, and more undos and redos do not search again.
// - Exporting a document whose history brush and history restore use a pending snapshot is
//   bit-identical to the preview of the resolved document at the same LOD. When the stroke in the
//   current retouch layers already has a source, it is used without a search, both in the export
//   and in the UI.
// - A document with pending strokes in a snapshot is saved and opened again: resolved, written back
//   to the snapshot and saved.
// - An entry with the stroke is chosen as history brush source before the search returns (the
//   stroke is in its snapshot, or only in a snapshot that it references). The source is rewritten
//   along with that entry, and painting with it does not search again. When nothing is found the
//   stroke is removed from the source too, without another search or notice.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/services/export/sidecar_service.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

import 'helpers/doc_v2_samples.dart';
import 'helpers/render_helpers.dart';

const _w = 480, _h = 360;

class _Grid extends Notifier<SourceInfo> {
  @override
  SourceInfo build() => sourceOf(_w, _h);
  void set(SourceInfo v) => state = v;
}

final _gridProvider = NotifierProvider<_Grid, SourceInfo>(_Grid.new);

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

/// A history brush stroke (snapshot [snap]) that covers [radius] around [pts]. With hardness 1 its
/// middle has the exact pixels of the snapshot.
RetouchStroke _h1(String id, List<Vec2> pts, String snap, {double radius = 20}) => RetouchStroke(
  stroke: strokeOf(id, pts, radius: radius, hardness: 1),
  toolId: 'history',
  toolVersion: 1,
  data: HistoryToolData(snapshotId: NodeId(snap)),
);

var _snapSerial = 0;

/// Snapshot of [d] now, like one created from a history entry by the history brush: develop,
/// retouch layers, local adjustments.
HistorySnapshot _snapOf(EditDocument d) => HistorySnapshot(
  label: 'snap',
  at: DateTime.utc(2026, 12, 9).add(Duration(minutes: _snapSerial++)),
  fromRevision: d.revision,
  develop: d.develop,
  retouch: d.retouch,
  locals: d.locals,
);

/// Data of the stroke [id] in snapshot [snap], or null when the stroke or the snapshot does not
/// exist.
SpotHealData? _inSnap(EditDocument d, String snap, String id) {
  final s = d.snapshots[NodeId(snap)];
  if (s is! HistorySnapshot) return null;
  for (final l in s.retouch.layers) {
    for (final r in l.strokes) {
      if (r is RetouchStroke && r.id == NodeId(id)) return r.data as SpotHealData;
    }
  }
  return null;
}

/// Ids of the unresolved spot heal strokes in [d], in the current retouch layers and in every
/// snapshot.
Set<String> _pendingAnywhere(EditDocument d) => {
  for (final s in d.retouchStrokes)
    if (s.data case SpotHealData(isPending: true)) s.id.value,
  for (final snap in d.snapshots.values)
    if (snap is HistorySnapshot)
      for (final l in snap.retouch.layers)
        for (final r in l.strokes)
          if (r is RetouchStroke && r.data is SpotHealData && (r.data as SpotHealData).isPending) r.id.value,
};

/// How often the stroke [id] occurs in [d], in the current retouch layers and in every snapshot.
int _occurrences(EditDocument d, String id) {
  var n = 0;
  for (final s in d.retouchStrokes) {
    if (s.id == NodeId(id)) n++;
  }
  for (final snap in d.snapshots.values) {
    if (snap is! HistorySnapshot) continue;
    for (final l in snap.retouch.layers) {
      for (final r in l.strokes) {
        if (r is RetouchStroke && r.id == NodeId(id)) n++;
      }
    }
  }
  return n;
}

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
    dir = Directory.systemTemp.createTempSync('lightkiln_spot_snap_');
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
    if (st().doc == null) docs().applyLoaded(EditDocument(source: c.read(_gridProvider)));
    return path;
  }

  Future<void> until(bool Function() done, {int seconds = 30, String? what}) async {
    final sw = Stopwatch()..start();
    while (!done()) {
      if (sw.elapsed.inSeconds >= seconds) fail('waited $seconds s: ${what ?? 'the condition was not met'}');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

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

  /// Creates snapshot [snap] from the current history entry and paints the history brush stroke [h]
  /// with it, in a new layer [layer] that stays when another one is deleted.
  void drawHistory(String snap, RetouchStroke h, {String? layer}) => docs().apply(
    (d) => d.withSnapshot(NodeId(snap), _snapOf(d)).appendRetouchStroke(h, newLayerId: layer == null ? null : NodeId(layer)),
    labelKeys: const ['historyBrushTitle'],
  );

  /// In every history entry, each occurrence of [id] in a snapshot equals [expected], where null
  /// means that it must not occur.
  void expectEverySnapshot(String id, Vec2? expected, String what) {
    for (var i = 0; i < st().history.length; i++) {
      final d = st().history[i].doc;
      for (final e in d.snapshots.entries) {
        final got = _inSnap(d, e.key.value, id);
        if (expected == null) {
          expect(got, isNull, reason: '$what: history entry $i, snapshot ${e.key.value} still has $id');
        } else if (got != null) {
          expect(got.offset, expected, reason: '$what: history entry $i, snapshot ${e.key.value}, $id');
        }
      }
    }
  }

  Future<Uint8List> render(EditDocument d) async {
    final r = await DocRenderExecutor(shaders).render(
      DocRenderRequest(
        document: d,
        purpose: DocPurpose.viewport,
        source: CanonicalSource(image, d.source),
        outputLod: 0,
      ),
    );
    try {
      return await _bytes(r.image);
    } finally {
      r.dispose();
    }
  }

  /// Number of bytes that differ between [a] and [b] in the rectangle [x0, x1) × [y0, y1), where
  /// the image is [_w] wide.
  int diffIn(Uint8List a, Uint8List b, int x0, int y0, int x1, int y1) {
    var n = 0;
    for (var y = y0; y < y1; y++) {
      for (var i = (y * _w + x0) * 4; i < (y * _w + x1) * 4; i++) {
        if (a[i] != b[i]) n++;
      }
    }
    return n;
  }

  test('the search is running when the snapshot is taken: the snapshot gets the source, and a history brush stroke that uses it shows the healed area', () async {
    await open('a.jpg');
    gate = Completer<void>();
    draw(_spot('s_1', const [Vec2(240, 180), Vec2(252, 186)]));
    // The search has not returned: create a snapshot from the current history entry and cover the
    // stroke with a history brush stroke that uses it.
    drawHistory('h_1', _h1('s_h1a', const [Vec2(238, 179), Vec2(254, 187)], 'h_1'));
    expect(_inSnap(doc(), 'h_1', 's_1')!.isPending, isTrue);
    gate!.complete();
    await until(() => resolved('s_1'), what: 'source written back');
    await settle();
    expect(searched, hasLength(1));
    final o = dataOf(doc(), 's_1').offset!;
    expect(_inSnap(doc(), 'h_1', 's_1')?.offset, o, reason: 'the stroke in the snapshot has the same source');
    expectEverySnapshot('s_1', o, 'after the write-back');
    expect(_pendingAnywhere(doc()), isEmpty);
    expect(notices, isEmpty);
    // The area of the history brush is byte-identical to the document without the history brush
    // stroke, since the stroke in the snapshot is healed, and differs from the unhealed look.
    final now = await render(doc());
    final noBrush = await render(doc().removeRetouchStrokesWhere((s) => s.id == const NodeId('s_h1a')));
    final unfixed = await render(doc().removeRetouchStrokesWhere((s) => s.id == const NodeId('s_1') || s.id == const NodeId('s_h1a')));
    expect(diffIn(now, noBrush, 236, 176, 257, 190), 0, reason: 'the area of the history brush looks healed');
    expect(diffIn(noBrush, unfixed, 236, 176, 257, 190), greaterThan(50), reason: 'the stroke does change that area');
  });

  test('nothing found: also removed from the snapshot, with only one notice', () async {
    SourceProbe.debugOverride = (_) async => sourceOf(64, 48);
    c.read(_gridProvider.notifier).set(sourceOf(64, 48));
    await open('tiny.jpg', img: small);
    gate = Completer<void>();
    draw(_spot('s_1', const [Vec2(10, 24), Vec2(54, 24)], radius: 14));
    drawHistory('h_1', _h1('s_h1a', const [Vec2(30, 24)], 'h_1', radius: 8));
    expect(_inSnap(doc(), 'h_1', 's_1')!.isPending, isTrue);
    gate!.complete();
    await until(() => searched.isNotEmpty, what: 'search returned');
    expect(searched.single.$2, isNull);
    await settle();
    expect(notices, [EditNoticeKind.spotHealNoSource]);
    expect(has(doc(), 's_1'), isFalse);
    expect(has(doc(), 's_h1a'), isTrue);
    expect(_occurrences(doc(), 's_1'), 0, reason: 'removed from the snapshot too');
    for (final e in st().history) {
      expect(_occurrences(e.doc, 's_1'), 0, reason: 'the history, snapshots included, does not keep the stroke');
    }
    await settle();
    expect(notices, hasLength(1), reason: 'only one notice');
    expect(rs().idle, isTrue);
  });

  test('the stroke is only in a snapshot (its layer was deleted, or it was never elsewhere): searched on the state of the snapshot and written back to it', () async {
    await open('a.jpg');
    gate = Completer<void>();
    draw(_spot('s_1', const [Vec2(240, 180), Vec2(252, 186)]));
    final spotLayer = doc().retouch.layers.single.id;
    drawHistory('h_1', _h1('s_h1a', const [Vec2(238, 179), Vec2(254, 187)], 'h_1'), layer: 'r_hist');
    // Delete the layer of the stroke, so that it remains only in the snapshot.
    docs().apply(
      (d) => d.copyWith(retouch: RetouchStack(layers: [for (final l in d.retouch.layers) if (l.id != spotLayer) l])),
      labelKeys: const ['delete'],
    );
    expect(has(doc(), 's_1'), isFalse);
    expect(_inSnap(doc(), 'h_1', 's_1')!.isPending, isTrue);
    gate!.complete();
    await until(() => _inSnap(doc(), 'h_1', 's_1')?.isPending == false, what: 'written back to the snapshot');
    await settle();
    expect(_inSnap(doc(), 'h_1', 's_1')!.offset, isNotNull);
    expect(notices, isEmpty);
    expect(_pendingAnywhere(doc()), isEmpty);
    expect(rs().idle, isTrue);

    // Only in the snapshot from the start (gone from the document before it was resolved, or saved
    // by an earlier version): searched on the state of the snapshot.
    searched.clear();
    final snap = HistorySnapshot(
      label: 'snap',
      at: DateTime.utc(2026, 12, 9, 12),
      fromRevision: 0,
      retouch: RetouchStack(
        layers: [
          RetouchLayer(id: const NodeId('r_old'), strokes: [_spot('s_2', const [Vec2(120, 90), Vec2(128, 96)])]),
        ],
      ),
    );
    docs().apply(
      (d) => d.withSnapshot(const NodeId('h_2'), snap).appendRetouchStroke(_h1('s_h1b', const [Vec2(124, 93)], 'h_2')),
      labelKeys: const ['historyBrushTitle'],
    );
    await until(() => _inSnap(doc(), 'h_2', 's_2')?.isPending == false, what: 'the stroke that is only in the snapshot is written back');
    expect(searched.map((e) => e.$1.value), ['s_2']);
    final o = _inSnap(doc(), 'h_2', 's_2')!.offset!;
    expect(o, searched.single.$2);
    // Searching on the state of the snapshot gives the same result as taking its content as a
    // document.
    final ex = DocRenderExecutor(shaders);
    final asDoc = EditDocument(source: doc().source, develop: snap.develop, retouch: snap.retouch);
    expect(await ex.searchSpotHeal(asDoc, const NodeId('s_2'), CanonicalSource(image, asDoc.source)), o);
    expect(_pendingAnywhere(doc()), isEmpty);
  });

  test('undone before the search returns and redone later: the snapshot in the redone entry has the source, and more undos and redos do not search again', () async {
    await open('a.jpg');
    gate = Completer<void>();
    draw(_spot('s_1', const [Vec2(240, 180), Vec2(252, 186)]));
    drawHistory('h_1', _h1('s_h1a', const [Vec2(238, 179), Vec2(254, 187)], 'h_1'));
    docs().undo();
    expect(doc().snapshots, isEmpty);
    expect(dataOf(doc(), 's_1').isPending, isTrue);
    gate!.complete();
    await until(() => resolved('s_1'), what: 'source written back');
    await settle();
    final o = dataOf(doc(), 's_1').offset!;
    docs().redo();
    expect(has(doc(), 's_h1a'), isTrue);
    expect(_inSnap(doc(), 'h_1', 's_1')?.offset, o, reason: 'the snapshot in the redone history entry has the source too');
    expect(_pendingAnywhere(doc()), isEmpty);
    await settle();
    for (var i = 0; i < 3; i++) {
      docs().undo();
      docs().undo();
      docs().redo();
      docs().redo();
    }
    await settle();
    expect(searched, hasLength(1), reason: 'no more searches');
    expect(_inSnap(doc(), 'h_1', 's_1')?.offset, o);
    expect(rs().idle, isTrue);
  });

  test('history brush and history restore with such a snapshot: exporting the document with a pending snapshot is bit-identical to the preview after resolving', () async {
    await open('a.jpg');
    final src = sourceOf(_w, _h);
    final snap = HistorySnapshot(
      label: 'snap',
      at: DateTime.utc(2026, 12, 9, 13),
      fromRevision: 0,
      retouch: RetouchStack(
        layers: [
          RetouchLayer(
            id: const NodeId('r_old'),
            strokes: [
              _spot('s_1', const [Vec2(200, 150), Vec2(212, 160)]),
              _spot('s_2', const [Vec2(340, 250)], radius: 7),
            ],
          ),
        ],
      ),
    );
    final pendingDoc = EditDocument(
      source: src,
      develop: const DevelopParams(exposure: 0.3),
      retouch: RetouchStack(
        layers: [
          RetouchLayer(id: const NodeId('r_now'), strokes: [_h1('s_h1a', const [Vec2(198, 148), Vec2(214, 162)], 'h_1')]),
        ],
      ),
      locals: [
        LocalAdjustment(
          id: const NodeId('l_h2'),
          components: [
            BrushComponent(id: const NodeId('c_h2'), strokes: [strokeOf('s_b2', const [Vec2(340, 250)], radius: 22, hardness: 1)]),
          ],
          effect: const HistoryRestoreEffect(NodeId('h_1')),
        ),
      ],
      snapshots: {const NodeId('h_1'): snap},
    );
    final source = CanonicalSource(image, src);
    // Resolving before the export fills in the snapshot too.
    final res = await DocRenderExecutor(shaders).resolvePendingSpotHeals(pendingDoc, source);
    expect(res.notFound, isEmpty);
    expect(_pendingAnywhere(res.document), isEmpty, reason: 'resolving before the export covers the snapshots too');
    // In the UI the resolver writes it back.
    gate = null;
    docs().applyLoaded(pendingDoc);
    await until(() => _pendingAnywhere(doc()).isEmpty, what: 'the resolver writes back the stroke in the snapshot');
    await settle();
    expect(_inSnap(doc(), 'h_1', 's_1')!.offset, _inSnap(res.document, 'h_1', 's_1')!.offset);
    expect(_inSnap(doc(), 'h_1', 's_2')!.offset, _inSnap(res.document, 'h_1', 's_2')!.offset);
    final preview = await render(doc());
    final exported = await Exporter.renderPixels(shaders: shaders, document: pendingDoc, source: source);
    final withoutFix = await render(
      pendingDoc.copyWith(snapshots: {const NodeId('h_1'): HistorySnapshot(label: 'snap', at: snap.at, fromRevision: 0)}),
    );
    try {
      final e = exported.pixels.bytes;
      expect(e.length, preview.length);
      var diff = 0;
      for (var i = 0; i < e.length; i++) {
        if (e[i] != preview[i]) diff++;
      }
      expect(diff, 0, reason: 'the export with a pending snapshot and the preview after resolving differ in $diff bytes');
      expect(diffIn(preview, withoutFix, 196, 146, 216, 164), greaterThan(50), reason: 'the history brush uses the healed stroke in the snapshot');
      expect(diffIn(preview, withoutFix, 332, 242, 349, 259), greaterThan(50), reason: 'the history restore uses the healed s_2 in the snapshot');
    } finally {
      exported.pixels.dispose();
    }
    // The same with a geometry other than the identity.
    const turned = DocumentGeometry(
      orient: OrientGeometry(quarterTurns: 1, straighten: 3),
      crop: CropBox(x: 0.05, y: 0.04, width: 0.9, height: 0.9),
    );
    final after = await render(doc().copyWith(geometry: turned));
    final out = await Exporter.renderPixels(
      shaders: shaders,
      document: pendingDoc.copyWith(geometry: turned),
      source: source,
    );
    try {
      expect(listEquals(out.pixels.bytes, after), isTrue, reason: 'geometry other than the identity: the export equals the preview after resolving');
    } finally {
      out.pixels.dispose();
    }
  });

  for (final (where, referenced) in [('in the snapshot of the source', false), ('in a snapshot referenced by the source', true)]) {
    /// Paints a spot heal stroke and chooses the last history entry as source before the search
    /// returns. With [referenced], the layer of the stroke is replaced in that entry by a layer
    /// with the history brush stroke [history], so that the stroke is only in snapshot h_1
    /// referenced by [history]. Returns the source before the search is let through.
    HistoryBrushSource drawAndSelect(RetouchStroke spot, RetouchStroke history) {
      gate = Completer<void>();
      draw(spot);
      if (referenced) {
        docs().apply(
          (d) => d
              .withSnapshot(const NodeId('h_1'), _snapOf(d))
              .copyWith(retouch: RetouchStack(layers: [RetouchLayer(id: const NodeId('r_hist'), strokes: [history])])),
          labelKeys: const ['historyBrushTitle'],
        );
      }
      c.read(historyPanelProvider.notifier).selectBrushSource(st().index);
      return c.read(historyPanelProvider).brushSource!;
    }

    /// Every occurrence of [id] in the source, in its snapshot and those it references.
    List<SpotHealData> inSource(String id) {
      final s = c.read(historyPanelProvider).brushSource!;
      return [
        for (final snap in [s.snapshot, ...s.referenced.values.whereType<HistorySnapshot>()])
          for (final l in snap.retouch.layers)
            for (final r in l.strokes)
              if (r is RetouchStroke && r.id == NodeId(id)) r.data as SpotHealData,
      ];
    }

    /// Jumps back to the entry of the opening and paints a history brush stroke with the current
    /// source.
    Future<void> paintFromStart(List<Vec2> pts, {double radius = 20}) async {
      docs().jumpTo(0);
      expect(doc().snapshots, isEmpty);
      final s = c.read(historyPanelProvider).brushSource!;
      docs().apply(
        (d) => s.writeInto(d).appendRetouchStroke(_h1('s_new', pts, s.snapshotId.value, radius: radius)),
        labelKeys: const ['historyBrushTitle'],
      );
      expect(_pendingAnywhere(doc()), isEmpty, reason: 'the snapshot written to the document has no unresolved strokes');
      await settle();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(rs().idle, isTrue);
    }

    test('chosen as source before the search returns (stroke $where): the source gets the offset too, the marker follows its entry, and painting with it does not search again', () async {
      await open('a.jpg');
      final before = drawAndSelect(
        _spot('s_1', const [Vec2(240, 180), Vec2(252, 186)]),
        _h1('s_h1a', const [Vec2(238, 179), Vec2(254, 187)], 'h_1'),
      );
      expect(inSource('s_1').map((d) => d.isPending), [true]);
      final entry = st().index;
      gate!.complete();
      await until(() => _pendingAnywhere(doc()).isEmpty, what: 'written back');
      await settle();
      final o = searched.single.$2!;
      expect(inSource('s_1').map((d) => d.offset), [o], reason: 'the stroke in the source has the same offset');
      final now = c.read(historyPanelProvider).brushSource!;
      expect(now.snapshotId, before.snapshotId);
      expect(now.entryId, st().history[entry].id, reason: 'points to the current id of that entry');
      c.read(historyPanelProvider.notifier).selectBrushSource(entry);
      expect(identical(c.read(historyPanelProvider).brushSource, now), isTrue, reason: 'choosing the same entry again gives the same source');
      await paintFromStart(const [Vec2(238, 179), Vec2(254, 187)]);
      expect(searched, hasLength(1), reason: 'no more searches');
      expect(notices, isEmpty);
    });

    test('chosen as source before the search returns (stroke $where), nothing found: the stroke is removed from the source too, the marker points to the remaining entry, and painting with it neither searches nor notifies again', () async {
      SourceProbe.debugOverride = (_) async => sourceOf(64, 48);
      c.read(_gridProvider.notifier).set(sourceOf(64, 48));
      await open('tiny.jpg', img: small);
      final before = drawAndSelect(
        _spot('s_1', const [Vec2(10, 24), Vec2(54, 24)], radius: 14),
        _h1('s_h1a', const [Vec2(30, 24)], 'h_1', radius: 8),
      );
      expect(inSource('s_1').map((d) => d.isPending), [true]);
      final entries = st().history.length;
      gate!.complete();
      await until(() => searched.isNotEmpty, what: 'search returned');
      expect(searched.single.$2, isNull);
      await settle();
      expect(st().history.length, lessThan(entries), reason: 'precondition: the entry that painted the stroke was removed');
      expect(inSource('s_1'), isEmpty);
      final now = c.read(historyPanelProvider).brushSource!;
      expect(now.snapshotId, before.snapshotId);
      expect(now.entryId, st().history.last.id, reason: 'points to the current id of that entry, or of the earlier entry with the same content when it was removed');
      expect(now.snapshot.retouch, st().history.last.doc.retouch);
      await paintFromStart(const [Vec2(30, 24)], radius: 8);
      expect(searched, hasLength(1), reason: 'no more searches');
      expect(notices, [EditNoticeKind.spotHealNoSource], reason: 'one notice in total');
    });
  }

  test('resolving before the export: when the stroke has a source in the current retouch layers and is pending in the snapshot, that source is used without a search', () async {
    final src = sourceOf(_w, _h);
    final spot = _spot('s_1', const [Vec2(200, 150), Vec2(212, 160)]);
    const offset = Vec2(-40, 30);
    final resolvedStroke = RetouchStroke(
      stroke: spot.stroke,
      toolId: spot.toolId,
      toolVersion: spot.toolVersion,
      data: const SpotHealData(offset: offset),
    );
    final d = EditDocument(
      source: src,
      retouch: RetouchStack(layers: [RetouchLayer(id: const NodeId('r'), strokes: [resolvedStroke])]),
      snapshots: {
        const NodeId('h_1'): HistorySnapshot(
          label: 'snap',
          at: DateTime.utc(2026, 12, 9, 14),
          fromRevision: 0,
          retouch: RetouchStack(layers: [RetouchLayer(id: const NodeId('r'), strokes: [spot])]),
        ),
      },
    );
    final before = DocRenderExecutor.debugSpotSearches.length;
    final res = await DocRenderExecutor(shaders).resolvePendingSpotHeals(d, CanonicalSource(image, src));
    expect(DocRenderExecutor.debugSpotSearches.length, before, reason: 'no search');
    expect(_inSnap(res.document, 'h_1', 's_1')!.offset, offset);
    expect(_pendingAnywhere(res.document), isEmpty);
    // The same in the UI: opening such a document fills in the stroke in the snapshot without a
    // search.
    await open('a.jpg');
    docs().applyLoaded(d);
    await until(() => _pendingAnywhere(doc()).isEmpty, what: 'the stroke in the snapshot is filled in');
    await settle();
    expect(searched, isEmpty);
    expect(_inSnap(doc(), 'h_1', 's_1')!.offset, offset);
    expect(notices, isEmpty);
  });

  test('a document with pending strokes in a snapshot is saved and opened again: resolved, written back to the snapshot and saved', () async {
    c.dispose();
    c = container(sidecar: true);
    await c.read(shaderRegistryProvider.future);
    final path = await open('a.jpg');
    // The search never returns (app closed during the search).
    gate = Completer<void>();
    draw(_spot('s_1', const [Vec2(240, 180), Vec2(252, 186)]));
    drawHistory('h_1', _h1('s_h1a', const [Vec2(238, 179), Vec2(254, 187)], 'h_1'));
    await c.read(sidecarSyncProvider.notifier).settle();
    final sidecar = File(SidecarService.sidecarPath(path));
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
    expect(_inSnap(doc(), 'h_1', 's_1')!.isPending, isTrue);
    await until(() => _pendingAnywhere(doc()).isEmpty, what: 'resolved after opening, snapshots included');
    expect(searched, hasLength(1));
    expect(_inSnap(doc(), 'h_1', 's_1')!.offset, dataOf(doc(), 's_1').offset);
    await c.read(sidecarSyncProvider.notifier).settle();
    expect(sidecar.readAsStringSync(), isNot(contains('"pending"')));
  });
}
