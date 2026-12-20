// 恢复历史画面进图的规则（DocGraphBuilder.localApplies / _placeLocals，开关 DocGraphBuilder.historyRestoreEnabled）：
// - 开关打开：HistoryApply 紧跟在这个局部调整的 MaskCompose 之后（与 LocalApply 同一处），在局部调整的列表里按顺序；
//   截断点 localsApplied = 锐化之前的全部节点；用途 historyRestoreSource 截到那里；
// - 快照的状态：能用（ok）才进图；不存在、读不懂的不进图；在快照的子文档里，嵌套的引用不早于所在快照时是缺失，不进图；
// - 节点的指纹随快照 id、快照和更早的快照的内容、局部调整的数量、反相变，组件、名字、当前的调色都不改变它；
// - 开关关着（产品）：带恢复历史画面的文档的节点清单与去掉它时相同（界面上当成中性），蒙版显示照旧有它的蒙版节点。
// 纯 Dart：只看清单，不执行
import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/render/graph/v2/doc_executor.dart';
import 'package:e4pix/render/graph/v2/doc_graph.dart';
import 'package:e4pix/render/graph/v2/doc_purposes.dart';

import '../../helpers/doc_v2_samples.dart';

const _snapId = NodeId('h_snap');

BrushComponent _brush(String id, {double x = 100}) => BrushComponent(
  id: NodeId(id),
  strokes: [strokeOf('s_$id', [Vec2(x, 100), Vec2(x + 100, 120)])],
);

LocalAdjustment _restore(String id, NodeId snap, {double amount = 1, bool invert = false, double x = 100}) =>
    LocalAdjustment(
      id: NodeId(id),
      amount: amount,
      invert: invert,
      components: [_brush('c_$id', x: x)],
      effect: HistoryRestoreEffect(snap),
    );

HistorySnapshot _snap(int day, {List<LocalAdjustment> locals = const [], double exposure = 0.3}) => HistorySnapshot(
  label: 'd$day',
  at: DateTime.utc(2026, 1, day),
  fromRevision: day,
  develop: DevelopParams(exposure: exposure),
  locals: locals,
);

/// 参数局部调整 A、恢复历史画面 B、参数局部调整 C；锐化开着
EditDocument _doc({LocalAdjustment? b, Map<NodeId, Snapshot>? snapshots, bool sharpen = true}) => EditDocument(
  source: sourceOf(600, 400),
  develop: DevelopParams(exposure: 0.2, sharpenAmount: sharpen ? 30 : 0),
  locals: [
    localOf('l_a', [_brush('c_a')], {'exposure': 1}),
    ?b,
    localOf('l_c', [_brush('c_c', x: 300)], {'exposure': -1}),
  ],
  snapshots: snapshots ?? {_snapId: _snap(5)},
);

List<(DocNodeKind, String)> _nodes(List<DocNode> nodes) => [for (final n in nodes) (n.kind, n.id)];

void main() {
  tearDown(() => DocGraphBuilder.historyRestoreEnabled = false);

  group('开关打开', () {
    setUp(() => DocGraphBuilder.historyRestoreEnabled = true);

    test('HistoryApply 紧跟在它的 MaskCompose 之后，在局部调整的列表里按顺序', () {
      final g = DocGraphBuilder.build(_doc(b: _restore('l_b', _snapId)));
      final ids = [for (final n in g.nodes) n.id];
      final at = ids.indexOf('history:l_b');
      expect(at, greaterThan(0));
      expect(ids[at - 1], 'compose:l_b');
      expect(g.maskEnd[const NodeId('l_b')], at, reason: '蒙版的截断点在它之前');
      expect(ids.indexOf('apply:l_a'), lessThan(ids.indexOf('compose:l_b')));
      expect(ids.indexOf('compose:l_c'), greaterThan(at));
      final node = g.nodes[at] as HistoryApplyNode;
      expect(node.snapshotId, _snapId);
      expect(node.kind, DocNodeKind.historyApply);
      expect(DocGraphBuilder.localApplies(node.local, g.doc), isTrue);
    });

    test('截断点 localsApplied：锐化之前的全部节点；没有锐化时就是全部；用途 historyRestoreSource 截到那里', () {
      final doc = _doc(b: _restore('l_b', _snapId));
      final g = DocGraphBuilder.build(doc);
      expect(g.nodes.last, isA<DocSharpenNode>());
      expect(_nodes(g.nodesFor(DocTap.localsApplied)), _nodes(g.nodes.sublist(0, g.nodes.length - 1)));
      expect(g.nodesFor(DocTap.localsApplied).last.id, 'apply:l_c');
      final plain = DocGraphBuilder.build(_doc(b: _restore('l_b', _snapId), sharpen: false));
      expect(_nodes(plain.nodesFor(DocTap.localsApplied)), _nodes(plain.nodes));
      final source = DocRenderExecutor.plan(doc, DocPurpose.historyRestoreSource);
      expect(source.tap, DocTap.localsApplied);
      expect([for (final n in source.nodes) (n.kind, n.id)], _nodes(g.nodesFor(DocTap.localsApplied)));
      expect(DocPurpose.historyRestoreSource.spec.tiles, isTrue);
    });

    test('快照能用才进图；不存在、读不懂的不进图（数据原样）', () {
      final unknown = UnknownSnapshot(RawJson(const {'label': 'u'}));
      final cases = <String, (NodeId, bool)>{
        'ok': (_snapId, true),
        'missing': (const NodeId('h_gone'), false),
        'unreadable': (const NodeId('h_u'), false),
      };
      for (final e in cases.entries) {
        final b = _restore('l_b', e.value.$1);
        final doc = _doc(b: b, snapshots: {_snapId: _snap(5), const NodeId('h_u'): unknown});
        final kinds = [for (final n in DocGraphBuilder.build(doc).nodes) n.kind];
        expect(kinds.contains(DocNodeKind.historyApply), e.value.$2, reason: e.key);
        expect(DocGraphBuilder.localApplies(b, doc), e.value.$2, reason: e.key);
        if (!e.value.$2) {
          expect(_nodes(DocGraphBuilder.build(doc).nodes), _nodes(DocGraphBuilder.build(_doc(snapshots: doc.snapshots)).nodes),
              reason: '${e.key}：与去掉它时相同');
        }
      }
    });

    test('快照的子文档里：嵌套的引用早于所在快照的进图，不早于的（可能成环）是缺失、不进图', () {
      const early = NodeId('h_early'), late = NodeId('h_late'), outer = NodeId('h_outer');
      final inner = [_restore('l_in_early', early), _restore('l_in_late', late, x: 300)];
      final doc = _doc(
        b: _restore('l_b', outer),
        snapshots: {early: _snap(1), outer: _snap(10, locals: inner), late: _snap(20)},
      );
      final sub = doc.snapshotDocumentWithLocals(outer)!;
      expect(sub.snapshotRefStatus(late), SnapshotRefStatus.missing);
      expect(doc.snapshotRefStatus(late, within: doc.snapshots[outer] as HistorySnapshot), SnapshotRefStatus.notEarlier);
      final ids = [for (final n in DocGraphBuilder.build(sub).nodes) n.id];
      expect(ids, contains('history:l_in_early'));
      expect(ids, isNot(contains('history:l_in_late')));
      expect(ids, isNot(contains('compose:l_in_late')));
    });

    test('指纹随快照 id、数量、反相、快照的内容、更早的快照变；组件、名字、当前的调色、更晚的快照都不改变它', () {
      int fp(EditDocument doc) => DocGraphBuilder.build(doc).nodes.whereType<HistoryApplyNode>().single.fp;
      const early = NodeId('h_early'), other = NodeId('h_other');
      final spot = RetouchStroke(
        stroke: strokeOf('s_spot', [const Vec2(200, 200)], radius: 6),
        toolId: 'spotHeal',
        toolVersion: 1,
        data: SpotHealData.pending,
      );
      final withSpot = EditDocument(source: sourceOf(600, 400)).appendRetouchStroke(spot, newLayerId: const NodeId('r_s'));
      final snap = _snap(5).withRetouch(withSpot.retouch);
      final snaps = <NodeId, Snapshot>{_snapId: snap, early: _snap(3), other: _snap(6)};
      final base = _restore('l_b', _snapId);
      final d = _doc(b: base, snapshots: snaps);
      final f0 = fp(d);
      expect(fp(_doc(b: _restore('l_b', other), snapshots: snaps)), isNot(f0));
      expect(fp(_doc(b: _restore('l_b', _snapId, amount: 0.5), snapshots: snaps)), isNot(f0));
      expect(fp(_doc(b: _restore('l_b', _snapId, invert: true), snapshots: snaps)), isNot(f0));
      // 快照的调色、修饰层、局部调整
      HistorySnapshot edited({DevelopParams? develop, RetouchStack? retouch, List<LocalAdjustment>? locals}) =>
          HistorySnapshot(
            label: snap.label,
            at: snap.at,
            fromRevision: snap.fromRevision,
            develop: develop ?? snap.develop,
            retouch: retouch ?? snap.retouch,
            locals: locals ?? snap.locals,
          );
      expect(fp(_doc(b: base, snapshots: {...snaps, _snapId: edited(develop: const DevelopParams(exposure: -2))})), isNot(f0));
      expect(fp(_doc(b: base, snapshots: {...snaps, _snapId: edited(retouch: RetouchStack.empty)})), isNot(f0));
      expect(
        fp(_doc(b: base, snapshots: {...snaps, _snapId: edited(locals: [localOf('l_s', [_brush('c_s')], {'exposure': 1})])})),
        isNot(f0),
      );
      // 快照里一笔污点修复写回：同一个 id 下快照换了内容
      final written = d.withSpotHealOffset(spot.id, const Vec2(40, 0));
      expect(written.snapshots[_snapId], isNot(same(snap)));
      expect(fp(written), isNot(f0));
      // 更早的快照变、多出一个更早的
      expect(fp(_doc(b: base, snapshots: {...snaps, early: _snap(3, exposure: 1)})), isNot(f0));
      expect(fp(_doc(b: base, snapshots: {...snaps, const NodeId('h_early2'): _snap(2)})), isNot(f0));
      // 不变的
      expect(fp(_doc(b: base.copyWith(components: [_brush('c_other', x: 250)]), snapshots: snaps)), f0);
      expect(fp(_doc(b: base.copyWith(name: '别的名字'), snapshots: snaps)), f0);
      expect(fp(d.copyWith(develop: d.develop.copyWith(exposure: 1.5))), f0);
      expect(fp(_doc(b: base, snapshots: {...snaps, other: _snap(6, exposure: 1)})), f0);
      expect(fp(_doc(b: base, snapshots: {...snaps, const NodeId('h_late'): _snap(9)})), f0);
    });
  });

  group('开关关着（产品）', () {
    test('带恢复历史画面的文档：节点清单、图的指纹与去掉它时相同；界面上当成中性', () {
      final b = _restore('l_b', _snapId);
      final doc = _doc(b: b);
      final without = _doc();
      for (final p in [DocPurpose.viewport, DocPurpose.export, DocPurpose.thumbnail]) {
        final a = DocRenderExecutor.plan(doc, p), w = DocRenderExecutor.plan(without, p);
        expect([for (final n in a.nodes) (n.kind, n.id, n.fp)], [for (final n in w.nodes) (n.kind, n.id, n.fp)], reason: '$p');
        expect(a.graphFp, w.graphFp, reason: '$p');
      }
      expect(DocGraphBuilder.localApplies(b, doc), isFalse);
      expect(DocGraphBuilder.build(doc).nodes.whereType<HistoryApplyNode>(), isEmpty);
    });

    test('蒙版显示：照旧有它的蒙版节点，没有 HistoryApply', () {
      final doc = _doc(b: _restore('l_b', _snapId));
      final kinds = [
        for (final n in DocRenderExecutor.plan(doc, DocPurpose.maskView, maskLocal: const NodeId('l_b')).nodes) n.kind,
      ];
      expect(kinds.last, DocNodeKind.maskCompose);
      expect(kinds, isNot(contains(DocNodeKind.historyApply)));
    });
  });
}
