// The transitive closure of snapshots (`EditDocument.snapshotClosure`) and the sub-document of a
// snapshot with its local adjustments (`snapshotDocumentWithLocals`).
//
// - Closure: two levels of nesting (history brush → history restore), missing references skipped,
//   unknown entries kept without following them, no endless loop on a cycle.
// - Sub-document: develop, retouch layers and local adjustments of the snapshot; source and
//   geometry of the document; only known snapshots older than this one. The same objects return the
//   same sub-document.
// - Sidecar round trip of a document with a closure: strokes that several snapshots share are
//   written as references and read back equal.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:e4pix/core/document/document.dart';
import 'package:e4pix/core/geometry/geometry_chain.dart';
import 'package:e4pix/core/geometry/vec.dart';
import 'package:e4pix/core/registry/registry.dart';
import 'package:e4pix/persistence/codec_v2/codec_v2.dart';

import '../helpers/codec_v2_helpers.dart';
import '../helpers/doc_v2_samples.dart';

final _src = sourceOf(600, 400);

Stroke _s(String id, double x) => strokeOf(id, [Vec2(x, 100), Vec2(x + 50, 120)]);

/// A history brush stroke whose source is snapshot [snap].
RetouchStroke _h1(String id, String snap, {double x = 100}) => RetouchStroke(
  stroke: _s(id, x),
  toolId: 'history',
  toolVersion: 1,
  data: HistoryToolData(snapshotId: NodeId(snap)),
);

/// A history restore adjustment with snapshot [snap].
LocalAdjustment _h2(String id, String snap, {double x = 300}) => LocalAdjustment(
  id: NodeId(id),
  components: [
    BrushComponent(id: NodeId('c_$id'), strokes: [_s('s_$id', x)]),
  ],
  effect: HistoryRestoreEffect(NodeId(snap)),
);

RetouchStack _layer(String id, List<RetouchItem> strokes) => RetouchStack(
  layers: [RetouchLayer(id: NodeId(id), strokes: strokes)],
);

HistorySnapshot _snap(
  int day, {
  List<RetouchItem> retouch = const [],
  List<LocalAdjustment> locals = const [],
  double exposure = 0,
}) => HistorySnapshot(
  label: 'd$day',
  at: DateTime.utc(2026, 1, day),
  fromRevision: day,
  develop: DevelopParams(exposure: exposure),
  retouch: retouch.isEmpty ? RetouchStack.empty : _layer('r_d$day', retouch),
  locals: locals,
);

const _a = NodeId('h_a'), _b = NodeId('h_b'), _u = NodeId('h_u'), _gone = NodeId('h_gone');

void main() {
  group('闭包', () {
    test('两层嵌套：历史记录画笔引用的快照里，恢复历史画面又引用更早的；按找到的先后排', () {
      final b = _snap(1, exposure: 0.1);
      final a = _snap(2, locals: [_h2('l_a', 'h_b')]);
      final doc = EditDocument(source: _src, snapshots: {_b: b, _a: a, const NodeId('h_other'): _snap(3)});
      final c = doc.snapshotClosure(_snap(10, retouch: [_h1('s_1', 'h_a')]));
      expect(c.keys, [_a, _b]);
      expect(identical(c[_a], a), isTrue);
      expect(identical(c[_b], b), isTrue);
    });

    test('引用缺失的跳过；读不懂的原样带上、不往下找', () {
      final unknown = UnknownSnapshot(RawJson(const {'label': 'x', 'mystery': 1}));
      final doc = EditDocument(source: _src, snapshots: {_u: unknown});
      final c = doc.snapshotClosure(_snap(10, retouch: [_h1('s_1', 'h_gone')], locals: [_h2('l_1', 'h_u')]));
      expect(c.keys, [_u]);
      expect(identical(c[_u], unknown), isTrue);
    });

    test('手造的环（互相引用、引用自己）不死循环，每个快照只带一次', () {
      final a = _snap(1, retouch: [_h1('s_a', 'h_b'), _h1('s_a2', 'h_a')]);
      final b = _snap(2, locals: [_h2('l_b', 'h_a')]);
      final doc = EditDocument(source: _src, snapshots: {_a: a, _b: b});
      expect(doc.snapshotClosure(_snap(10, locals: [_h2('l_1', 'h_b'), _h2('l_2', 'h_b')])).keys, [_b, _a]);
      // Starting from a member of the cycle includes that member too, since it is referenced.
      expect(doc.snapshotClosure(a).keys, [_b, _a]);
    });

    test('只有别的工具、参数效果：闭包是空的', () {
      final doc = EditDocument(source: _src, snapshots: {_a: _snap(1)});
      final clone = RetouchStroke(stroke: _s('s_c', 10), toolId: 'clone', toolVersion: 1, data: const OffsetToolData(Vec2(5, 0)));
      final params = localOf('l_p', [BrushComponent(id: const NodeId('c_p'), strokes: [_s('s_p', 20)])], {'exposure': 1});
      expect(doc.snapshotClosure(_snap(10, retouch: [clone], locals: [params])), isEmpty);
    });
  });

  group('带局部调整的快照子文档', () {
    const geometry = DocumentGeometry(orient: OrientGeometry(quarterTurns: 1, straighten: 3));
    const snapId = NodeId('h_snap'), earlyId = NodeId('h_early'), lateId = NodeId('h_late');
    final early = _snap(1, exposure: 0.2);
    final late = _snap(20);
    final snap = _snap(10, retouch: [_h1('s_1', 'h_early')], locals: [_h2('l_1', 'h_late')], exposure: 0.4);
    EditDocument doc() => EditDocument(
      source: _src,
      develop: const DevelopParams(exposure: -1),
      geometry: geometry,
      locals: [_h2('l_cur', 'h_snap')],
      snapshots: {earlyId: early, snapId: snap, lateId: late, _u: UnknownSnapshot(RawJson(const {'label': 'u'}))},
    );

    test('内容：快照的 develop、修饰层、局部调整，这份文档的源图和几何，只带比它早的、读得懂的快照', () {
      final d = doc();
      final sub = d.snapshotDocumentWithLocals(snapId)!;
      expect(identical(sub.source, d.source), isTrue);
      expect(identical(sub.geometry, d.geometry), isTrue);
      expect(identical(sub.develop, snap.develop), isTrue);
      expect(identical(sub.retouch, snap.retouch), isTrue);
      expect(identical(sub.locals, snap.locals), isTrue);
      expect(sub.snapshots.keys, [earlyId]);
      expect(sub.snapshots, d.snapshotDocument(snapId)!.snapshots);
      // A nested reference works when it is older than the snapshot. A later one (h_late) and the
      // snapshot itself are missing in the sub-document.
      expect(sub.snapshotRefStatus(earlyId), SnapshotRefStatus.ok);
      expect(sub.snapshotRefStatus(lateId), SnapshotRefStatus.missing);
      expect(sub.snapshotRefStatus(snapId), SnapshotRefStatus.missing);
      expect(d.snapshotDocumentWithLocals(_gone), isNull);
      expect(d.snapshotDocumentWithLocals(_u), isNull);
    });

    test('记忆：同一组对象再取是同一个对象；换了几何、快照表是新的', () {
      final d = doc();
      final a = d.snapshotDocumentWithLocals(snapId)!;
      expect(identical(d.snapshotDocumentWithLocals(snapId), a), isTrue);
      // Edits elsewhere (develop, local adjustments) keep the objects for geometry, source and
      // snapshots.
      final edited = d.copyWith(develop: const DevelopParams(exposure: 2), locals: const []);
      expect(identical(edited.snapshotDocumentWithLocals(snapId), a), isTrue);
      // A new geometry, such as one without the crop, gives a new sub-document with that geometry.
      final cropped = d.copyWith(geometry: geometry.copyWith(crop: const CropBox(x: 0.1, y: 0.1, width: 0.5, height: 0.5)));
      final b = cropped.snapshotDocumentWithLocals(snapId)!;
      expect(identical(b, a), isFalse);
      expect(identical(b.geometry, cropped.geometry), isTrue);
      expect(identical(cropped.snapshotDocumentWithLocals(snapId), b), isTrue);
      expect(identical(d.snapshotDocumentWithLocals(snapId), a), isTrue, reason: '原来那一组还记着');
      // A new snapshot map, in which an older snapshot was rewritten by a spot heal write-back,
      // gives a new sub-document with the new version.
      final early2 = early.withRetouch(_layer('r_new', [_h1('s_9', 'h_x')]));
      final rewritten = d.copyWith(snapshots: {...d.snapshots, earlyId: early2});
      final c = rewritten.snapshotDocumentWithLocals(snapId)!;
      expect(identical(c, a), isFalse);
      expect(identical(c.snapshots[earlyId], early2), isTrue);
    });
  });

  test('带闭包的文档 sidecar 往返：闭包里的快照与源快照共用的笔画写成引用，读回来内容相同、引用都能用', () {
    // The document of that history entry: a history brush stroke (source h_x) and a local
    // adjustment. h_x has the same adjustment with the same stroke.
    final shared = localOf('l_shared', [
      BrushComponent(id: const NodeId('c_shared'), strokes: [_s('s_shared', 200)]),
    ], {'exposure': 0.5});
    const hx = NodeId('h_x'), hsrc = NodeId('h_src');
    final entry = EditDocument(
      source: _src,
      retouch: _layer('r_1', [_h1('s_h', 'h_x')]),
      locals: [shared],
      snapshots: {hx: _snap(1, locals: [shared], exposure: -0.3)},
    );
    final source = HistorySnapshot(
      label: 'e',
      at: DateTime.utc(2026, 2, 1),
      fromRevision: 3,
      develop: entry.develop,
      retouch: entry.retouch,
      locals: entry.locals,
    );
    final referenced = entry.snapshotClosure(source);
    expect(referenced.keys, [hx]);
    // The current document is on another branch without h_x. The first stroke brings in the source
    // snapshot with its closure.
    final current = EditDocument(
      source: _src,
      retouch: _layer('r_2', [_h1('s_new', 'h_src', x: 400)]),
      snapshots: {hsrc: source, ...referenced},
    );
    final bytes = encodeV2Bytes(SidecarV2(document: current, writer: kTestWriter));
    final snaps = (jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>)['document']['snapshots'] as Map;
    expect(snaps.keys, ['h_src', 'h_x']);
    // The stroke in h_x was already written inline in h_src, so it is a reference.
    final inX = snaps['h_x']['locals'][0]['components'][0]['strokes'][0] as Map;
    expect(inX.keys.toList(), ['ref', 'fp']);
    final back = decodeV2Bytes(bytes).document;
    expect(back, current);
    expect(back.snapshots[hx], isA<HistorySnapshot>());
    expect(back.snapshotRefStatus(hx), SnapshotRefStatus.ok);
    expect(back.snapshotDocument(hsrc)!.snapshotRefStatus(hx), SnapshotRefStatus.ok);
    expect(encodeV2Bytes(SidecarV2(document: back, writer: kTestWriter)), bytes);
  });
}
