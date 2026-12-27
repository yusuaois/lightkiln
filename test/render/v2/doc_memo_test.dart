// The retouch plan and the keyer stored on the document object: the same request for the same
// document takes the existing ones. A changed document, canonical frame, base, output layer or cut
// does not take an old one. What is taken gives every tile the same key as a new one.
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/render/dither.dart';
import 'package:lightkiln/render/graph/shader_registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/render/tiles/tile_id.dart';

import '../../helpers/doc_v2_samples.dart';
import '../../helpers/render_helpers.dart';

const int _w = 480, _h = 320;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ShaderRegistry shaders;
  late DocRenderExecutor ex;
  late ui.Image image, other;
  late EditDocument doc;

  setUpAll(() async {
    shaders = await loadShaderRegistry();
    ex = DocRenderExecutor(shaders);
    image = await photoLikeSource(_w, _h);
    other = await photoLikeSource(_w, _h);
    final all = sampleDocs(_w, _h)['everything']!;
    // With denoise, whose method is part of the key of the base and differs between transient and
    // final requests.
    doc = all.copyWith(develop: all.develop.copyWith(denoiseLuma: 0.4));
    TileLayer.debugTileEdge = 64;
    TileLayer.debugSingleTileMaxEdge = 64;
  });
  tearDownAll(() {
    TileLayer.debugTileEdge = null;
    TileLayer.debugSingleTileMaxEdge = null;
    DocRenderExecutor.debugDocMemo = true;
    image.dispose();
    other.dispose();
  });

  DocRenderRequest req(EditDocument d, {int lod = 0, ui.Image? source, bool transient = false, NodeId? mask}) =>
      DocRenderRequest(
        document: d,
        purpose: mask == null ? DocPurpose.viewport : DocPurpose.maskView,
        source: CanonicalSource(source ?? image, d.source),
        outputLod: lod,
        transient: transient,
        maskLocal: mask,
      );

  /// Keys computed anew, without what is stored on the document.
  Map<String, int> fresh(DocRenderRequest r, {Iterable<TileId>? tiles}) {
    DocRenderExecutor.debugDocMemo = false;
    try {
      return ex.debugKeys(r, tiles: tiles);
    } finally {
      DocRenderExecutor.debugDocMemo = true;
    }
  }

  /// Computes the keys of [r], checks that they match new ones, and returns whether an existing
  /// keyer was taken.
  bool taken(DocRenderRequest r, String what, {Iterable<TileId>? tiles}) {
    final before = DocRenderExecutor.debugKeyerMemoHits;
    final got = ex.debugKeys(r, tiles: tiles);
    final hit = DocRenderExecutor.debugKeyerMemoHits > before;
    expect(got, fresh(r, tiles: tiles), reason: '$what: differs from the new keys');
    return hit;
  }

  test('the same request again takes the existing keyer, with the same keys as a new one; other tiles use it too', () {
    final d = doc.copyWith(revision: doc.revision + 1);
    expect(taken(req(d), 'first'), isFalse);
    expect(taken(req(d), 'second time'), isTrue);
    final tiles = DocRenderExecutor.outputLayer(d, DocPurpose.viewport, 0).tiles.toList();
    expect(tiles.length, greaterThan(4));
    expect(taken(req(d), 'first two tiles', tiles: tiles.take(2)), isTrue);
    expect(taken(req(d), 'the other tiles', tiles: tiles.skip(2)), isTrue);
    // Without the memo nothing is taken.
    DocRenderExecutor.debugDocMemo = false;
    final before = DocRenderExecutor.debugKeyerMemoHits;
    ex.debugKeys(req(d));
    DocRenderExecutor.debugDocMemo = true;
    expect(DocRenderExecutor.debugKeyerMemoHits, before);
  });

  test('a changed document, layer, base or cut does not take an old keyer and has the same keys as a new one; changing back takes it again', () {
    final d = doc.copyWith(revision: doc.revision + 2);
    final base = req(d);
    expect(taken(base, 'original'), isFalse);
    final keys0 = ex.debugKeys(base);

    // Document: develop, a brush stroke, a retouch stroke.
    final brush = d.locals.firstWhere((l) => l.components.any((c) => c is BrushComponent));
    final comp = brush.components.whereType<BrushComponent>().first;
    final edited = <String, EditDocument>{
      'develop': d.copyWith(develop: d.develop.copyWith(exposure: d.develop.exposure + 0.3)),
      'one brush stroke less': d.copyWith(
        locals: [
          for (final l in d.locals)
            l.id != brush.id
                ? l
                : l.copyWith(
                    components: [
                      for (final c in l.components)
                        c.id == comp.id ? comp.copyWith(strokes: comp.strokes.sublist(1)) : c,
                    ],
                  ),
        ],
      ),
      'one retouch stroke less': d.copyWith(
        retouch: RetouchStack(
          layers: [for (final l in d.retouch.layers) l.copyWith(strokes: l.strokes.sublist(0, l.strokes.length - 1))],
          extras: d.retouch.extras,
        ),
      ),
    };
    for (final e in edited.entries) {
      expect(taken(req(e.value), 'document changed (${e.key})'), isFalse, reason: e.key);
      expect(ex.debugKeys(req(e.value)), isNot(keys0), reason: '${e.key}: the keys did not change');
    }
    // Output layer, which also changes the canonical frame.
    expect(taken(req(d, lod: 1), 'LOD 1'), isFalse);
    expect(taken(req(d, lod: 2), 'LOD 2'), isFalse);
    // Base: another source, and a transient request, which denoises differently when the canonical
    // layer is coarser than full size.
    expect(taken(req(d, source: other), 'another source'), isFalse);
    expect(taken(req(d, lod: 3), 'LOD 3'), isFalse);
    expect(taken(req(d, lod: 3, transient: true), 'transient'), isFalse);
    expect(ex.debugKeys(req(d, lod: 3, transient: true)), isNot(ex.debugKeys(req(d, lod: 3))));
    // Cut: the mask view, with the same frame and base and therefore the same plan.
    final plans = DocRenderExecutor.debugPlanMemoHits;
    expect(taken(req(d, mask: brush.id), 'mask view'), isFalse);
    expect(DocRenderExecutor.debugPlanMemoHits, greaterThan(plans), reason: 'the plan for the same document, frame and base should be the existing one');
    // Debug switch: dither off.
    final dither = debugDisableDither;
    debugDisableDither = !dither;
    try {
      expect(taken(base, 'the dither switch changed'), isFalse);
    } finally {
      debugDisableDither = dither;
    }
    // Change back: the original keyer is still there and the keys are the same.
    expect(taken(base, 'changed back'), isTrue);
    expect(ex.debugKeys(base), keys0);
  });

  test('the retouch plan follows the retouch stack object: a document with only develop changed takes the existing one, a new retouch stack or snapshot map does not', () {
    final d = doc.copyWith(revision: doc.revision + 50);
    /// Whether computing the keys of [x] for the first time took an existing plan. The keys must
    /// match new ones.
    bool planTaken(EditDocument x, String what) {
      final before = DocRenderExecutor.debugPlanMemoHits;
      final got = ex.debugKeys(req(x));
      final hit = DocRenderExecutor.debugPlanMemoHits > before;
      expect(got, fresh(req(x)), reason: '$what: differs from the new keys');
      return hit;
    }

    planTaken(d, 'original');
    expect(planTaken(d.copyWith(develop: d.develop.copyWith(exposure: d.develop.exposure - 0.2)), 'only develop changed'), isTrue);
    final fewer = d.copyWith(
      retouch: RetouchStack(
        layers: [for (final l in d.retouch.layers) l.copyWith(strokes: l.strokes.sublist(0, l.strokes.length - 1))],
        extras: d.retouch.extras,
      ),
    );
    expect(planTaken(fewer, 'one retouch stroke less'), isFalse);
    expect(d.snapshots, isNotEmpty);
    expect(planTaken(d.copyWith(snapshots: {...d.snapshots}), 'another snapshot map object'), isFalse);
  });

  test('only the few most recently used documents are kept', () {
    final first = doc.copyWith(revision: doc.revision + 100);
    expect(taken(req(first), 'first document'), isFalse);
    expect(taken(req(first), 'first document again'), isTrue);
    for (var i = 1; i <= 12; i++) {
      taken(req(doc.copyWith(revision: doc.revision + 100 + i)), 'document ${i + 1}');
    }
    expect(taken(req(first), 'after a dozen other documents'), isFalse);
    expect(taken(req(first), 'once more'), isTrue);
  });
}
