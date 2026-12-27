// Rules for history restore in the graph (DocGraphBuilder.localApplies / _placeLocals), in pure
// Dart: only the manifest is checked, nothing runs.
// - HistoryApply comes right after the MaskCompose of its local adjustment, in the place of
//   LocalApply, in the order of the list. The tap localsApplied keeps all nodes before sharpen, and
//   the purpose historyRestoreSource cuts there.
// - Only a usable snapshot (ok) enters the graph, not a missing or unreadable one. In the
//   sub-document of a snapshot, a nested reference that is not older than the snapshot counts as
//   missing.
// - The node's fingerprint changes with the snapshot id, the content of the snapshot and of earlier
//   ones, and the amount and invert of the local adjustment, but not with its components or name or
//   the current develop parameters.
// - The mask view keeps its mask nodes and has no HistoryApply. The UI does not treat an active
//   history restore as neutral.
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_graph.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';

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

/// Parametric local adjustment A, history restore B, parametric local adjustment C, with sharpen
/// on.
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
  group('rules of the graph', () {
    test('HistoryApply comes right after its MaskCompose, in the order of the local adjustments', () {
      final g = DocGraphBuilder.build(_doc(b: _restore('l_b', _snapId)));
      final ids = [for (final n in g.nodes) n.id];
      final at = ids.indexOf('history:l_b');
      expect(at, greaterThan(0));
      expect(ids[at - 1], 'compose:l_b');
      expect(g.maskEnd[const NodeId('l_b')], at, reason: 'the tap of the mask is before it');
      expect(ids.indexOf('apply:l_a'), lessThan(ids.indexOf('compose:l_b')));
      expect(ids.indexOf('compose:l_c'), greaterThan(at));
      final node = g.nodes[at] as HistoryApplyNode;
      expect(node.snapshotId, _snapId);
      expect(node.kind, DocNodeKind.historyApply);
      expect(DocGraphBuilder.localApplies(node.local, g.doc), isTrue);
    });

    test('the tap localsApplied keeps all nodes before sharpen, or all nodes without sharpen, and the purpose historyRestoreSource cuts there', () {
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

    test('only a usable snapshot enters the graph, missing and unreadable ones do not (the data stays as it is)', () {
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
              reason: '${e.key}: same as without it');
        }
      }
    });

    test('sub-document of a snapshot: a nested reference older than the snapshot enters the graph, one that is not (a possible cycle) counts as missing', () {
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

    test('the fingerprint changes with the snapshot id, the amount, invert, the content of the snapshot and earlier snapshots, but not with components, name, the current develop parameters or later snapshots', () {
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
      // Develop, retouch layers and local adjustments of the snapshot.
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
      // A spot heal inside the snapshot writes its offset back: the snapshot under the same id has
      // new content.
      final written = d.withSpotHealOffset(spot.id, const Vec2(40, 0));
      expect(written.snapshots[_snapId], isNot(same(snap)));
      expect(fp(written), isNot(f0));
      // An earlier snapshot changes, and one more earlier snapshot is added.
      expect(fp(_doc(b: base, snapshots: {...snaps, early: _snap(3, exposure: 1)})), isNot(f0));
      expect(fp(_doc(b: base, snapshots: {...snaps, const NodeId('h_early2'): _snap(2)})), isNot(f0));
      // Changes that keep the fingerprint.
      expect(fp(_doc(b: base.copyWith(components: [_brush('c_other', x: 250)]), snapshots: snaps)), f0);
      expect(fp(_doc(b: base.copyWith(name: 'another name'), snapshots: snaps)), f0);
      expect(fp(d.copyWith(develop: d.develop.copyWith(exposure: 1.5))), f0);
      expect(fp(_doc(b: base, snapshots: {...snaps, other: _snap(6, exposure: 1)})), f0);
      expect(fp(_doc(b: base, snapshots: {...snaps, const NodeId('h_late'): _snap(9)})), f0);
    });
  });

  test('mask view: has the mask nodes of the local adjustment and cuts at MaskCompose; in the UI an active history restore is not neutral, one with a missing snapshot is', () {
    final restore = _restore('l_b', _snapId);
    final doc = _doc(b: restore);
    final shown = DocGraphBuilder.build(doc, maskLocal: restore.id).nodesFor(DocTap.mask(restore.id));
    expect(shown.last, isA<MaskComposeNode>());
    expect(shown.whereType<HistoryApplyNode>(), isEmpty);
    expect(DocGraphBuilder.localApplies(restore, doc), isTrue);
    final missing = _restore('l_b', const NodeId('h_none'));
    final without = _doc(b: missing);
    expect(DocGraphBuilder.localApplies(missing, without), isFalse);
    expect(DocGraphBuilder.build(without, maskLocal: missing.id).nodesFor(DocTap.mask(missing.id)).last, isA<MaskComposeNode>());
    expect(_nodes(DocGraphBuilder.build(without).nodes), _nodes(DocGraphBuilder.build(_doc()).nodes));
  });
}
