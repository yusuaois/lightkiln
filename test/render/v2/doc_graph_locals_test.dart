// Rules for local adjustments in the graph (DocGraphBuilder._placeLocals), in pure Dart: only the
// manifest is checked, nothing runs.
// - Components without effect stay out of the graph: opacity 0, or a brush without strokes that
//   adds or subtracts. mask_compose.frag folds in order starting from 0 and their step is the
//   identity, so the mask is the same without them. If nothing else is left and the mask is not
//   inverted, the whole local adjustment is skipped.
// - For the local adjustment shown by the mask view, the mask nodes enter the graph even when its
//   effect is neutral, its amount is 0 or it is off, so a new one shows its red overlay before any
//   parameter changes. LocalApply enters only when it is active.
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';

import '../../helpers/doc_v2_samples.dart';

const _exposure = {'exposure': 1.0};

EditDocument _doc(List<LocalAdjustment> locals) =>
    EditDocument(source: sourceOf(600, 400), locals: locals);

BrushComponent _emptyBrush(String id, [MaskOp op = MaskOp.add]) =>
    BrushComponent(id: NodeId(id), op: op);

BrushComponent _brush(String id) => BrushComponent(
  id: NodeId(id),
  strokes: [strokeOf('s_$id', const [Vec2(100, 100), Vec2(200, 120)])],
);

const _gradient = LinearGradientComponent(
  id: NodeId('c_lin'),
  start: Vec2(0, 0),
  end: Vec2(0, 400),
);

List<DocNodeKind> _kinds(EditDocument doc, {DocPurpose purpose = DocPurpose.viewport, NodeId? mask}) => [
  for (final n in DocRenderExecutor.plan(doc, purpose, maskLocal: mask).nodes) n.kind,
];

MaskComposeNode _compose(EditDocument doc) =>
    DocGraphBuilder.build(doc).nodes.whereType<MaskComposeNode>().single;

void main() {
  test('a local adjustment with only an empty brush (new, not painted yet) stays out of the graph', () {
    final doc = _doc([localOf('l_a', [_emptyBrush('c_a')], _exposure)]);
    expect(_kinds(doc), isNot(contains(DocNodeKind.maskCompose)));
    expect(_kinds(doc), isNot(contains(DocNodeKind.localApply)));
  });

  test('an inverted empty brush has a mask of 1 everywhere and enters the graph as usual', () {
    final doc = _doc([localOf('l_a', [_emptyBrush('c_a')], _exposure, invert: true)]);
    expect(_kinds(doc), containsAllInOrder([DocNodeKind.maskCompose, DocNodeKind.localApply]));
  });

  test('empty brushes that add or subtract and components with opacity 0 take no part in the fold; an empty brush that intersects stays', () {
    final doc = _doc([
      localOf('l_a', [
        _emptyBrush('c_add'),
        _gradient,
        _emptyBrush('c_sub', MaskOp.subtract),
        _brush('c_zero').copyWith(opacity: 0),
        _brush('c_live'),
        _emptyBrush('c_int', MaskOp.intersect),
      ], _exposure),
    ]);
    expect(
      [for (final c in _compose(doc).components) c.id.value],
      ['c_lin', 'c_live', 'c_int'],
    );
  });

  test('mask view: a local adjustment with a neutral effect also has mask nodes but no LocalApply; the viewport does not have it', () {
    final l = localOf('l_new', [_brush('c_a')], const {});
    final doc = _doc([l]);
    expect(_kinds(doc), isNot(contains(DocNodeKind.maskCompose)));
    final m = _kinds(doc, purpose: DocPurpose.maskView, mask: l.id);
    expect(m.last, DocNodeKind.maskCompose);
    expect(m, isNot(contains(DocNodeKind.localApply)));
  });

  test('mask view: local adjustments that are off or have amount 0 can be shown; an empty brush is folded as is', () {
    final off = localOf('l_off', [_brush('c_a')], _exposure).copyWith(enabled: false);
    final zero = localOf('l_zero', [_brush('c_b')], _exposure, amount: 0);
    final empty = localOf('l_empty', [_emptyBrush('c_c')], _exposure);
    final doc = _doc([off, zero, empty]);
    for (final l in [off, zero, empty]) {
      expect(_kinds(doc, purpose: DocPurpose.maskView, mask: l.id).last, DocNodeKind.maskCompose, reason: l.id.value);
    }
    final g = DocGraphBuilder.build(doc, maskLocal: empty.id);
    expect(g.nodes.whereType<MaskComposeNode>().single.components.single.id, const NodeId('c_c'));
  });

  test('mask view: with all components off there is no mask to show (none in maskEnd)', () {
    final l = localOf('l_a', [_brush('c_a').copyWith(enabled: false)], _exposure);
    expect(DocGraphBuilder.build(_doc([l]), maskLocal: l.id).maskEnd.containsKey(l.id), isFalse);
  });
}
