// 局部调整进图的规则（DocGraphBuilder._placeLocals）：
// - 不起作用的组件不进图（不透明度为 0；没有笔画的画笔做相加 / 相减）。mask_compose.frag 从 0 开始
//   按顺序折叠，这些组件的那一步是恒等，去掉后组合结果相同；只剩它们又不反相时整项跳过。
// - 蒙版显示（maskView）要看的局部调整：效果是中性的、数量为 0、关着时蒙版节点也进图（新建后还没调
//   参数就能看到红色提示），LocalApply 只在生效时进图。
// 纯 Dart：只看清单，不执行
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';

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
  test('只有空画笔的局部调整（新建后还没画）不进图', () {
    final doc = _doc([localOf('l_a', [_emptyBrush('c_a')], _exposure)]);
    expect(_kinds(doc), isNot(contains(DocNodeKind.maskCompose)));
    expect(_kinds(doc), isNot(contains(DocNodeKind.localApply)));
  });

  test('反相的空画笔：蒙版处处为 1，照常进图', () {
    final doc = _doc([localOf('l_a', [_emptyBrush('c_a')], _exposure, invert: true)]);
    expect(_kinds(doc), containsAllInOrder([DocNodeKind.maskCompose, DocNodeKind.localApply]));
  });

  test('相加 / 相减的空画笔、不透明度为 0 的组件不参与组合；相交的空画笔保留', () {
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

  test('蒙版显示：中性效果的局部调整也有蒙版节点（没有 LocalApply）；视图里没有它', () {
    final l = localOf('l_new', [_brush('c_a')], const {});
    final doc = _doc([l]);
    expect(_kinds(doc), isNot(contains(DocNodeKind.maskCompose)));
    final m = _kinds(doc, purpose: DocPurpose.maskView, mask: l.id);
    expect(m.last, DocNodeKind.maskCompose);
    expect(m, isNot(contains(DocNodeKind.localApply)));
  });

  test('蒙版显示：关着的、数量为 0 的局部调整也能看；空画笔照原样组合', () {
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

  test('蒙版显示：组件全关时没有蒙版可显示（maskEnd 里没有它）', () {
    final l = localOf('l_a', [_brush('c_a').copyWith(enabled: false)], _exposure);
    expect(DocGraphBuilder.build(_doc([l]), maskLocal: l.id).maskEnd.containsKey(l.id), isFalse);
  });
}
