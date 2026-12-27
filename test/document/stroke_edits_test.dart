// Changing a stroke that has been painted (`BrushComponentEdits`,
// `LocalAdjustmentActions.editStroke` and `deleteStroke`).
//
// - Replacing or removing a stroke keeps the other stroke objects. A stroke that is not found
//   changes nothing and adds no history. A component without strokes stays.
// - Dragging a slider is one history step that can be undone and redone.
// - Unknown fields stay with the stroke.
// - The same stroke in history snapshots does not change, and saving, loading and saving again
//   gives identical bytes.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/persistence/codec_v2/codec_v2.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';

import '../helpers/codec_v2_helpers.dart';
import '../helpers/document_samples.dart';

const _grid = SourceInfo(600, 400);
const _l = NodeId('l_a'), _c = NodeId('c_a'), _s1 = NodeId('s_1'), _s2 = NodeId('s_2'), _s3 = NodeId('s_3');

Stroke _stroke(NodeId id, double x, {JsonExtras? extras}) => Stroke(
  id: id,
  radius: 20,
  hardness: 0.5,
  opacity: 0.8,
  points: StrokePoints.fromVecs([Vec2(x, 100), Vec2(x + 40, 130)]),
  extras: extras,
);

BrushComponent _brush([List<Stroke>? strokes]) =>
    BrushComponent(id: _c, strokes: strokes ?? [_stroke(_s1, 50), _stroke(_s2, 150), _stroke(_s3, 250)]);

LocalAdjustment _local(BrushComponent c, {LocalEffect? effect}) =>
    LocalAdjustment(id: _l, components: [c], effect: effect ?? ParamsEffect(LocalParamValues(const {'exposure': 1})));

BrushComponent _brushOf(EditDocument d, [NodeId local = _l]) => d.localById(local)!.componentById(_c)! as BrushComponent;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('strokes of a brush component', () {
    test('replacing a stroke keeps the other objects; not found, or replaced by itself, returns the same component', () {
      final c = _brush();
      final next = c.replaceStroke(_s2, c.strokes[1].copyWith(radius: 40));
      expect(next.strokes.map((s) => s.radius), [20, 40, 20]);
      expect(identical(next.strokes[0], c.strokes[0]), isTrue);
      expect(identical(next.strokes[2], c.strokes[2]), isTrue);
      expect((next.id, next.op, next.opacity), (c.id, c.op, c.opacity));
      expect(identical(c.replaceStroke(const NodeId('s_x'), c.strokes[0]), c), isTrue);
      expect(identical(c.replaceStroke(_s2, c.strokes[1]), c), isTrue);
      expect(c.strokeById(_s3), same(c.strokes[2]));
      expect(c.strokeById(const NodeId('s_x')), isNull);
    });

    test('removing a stroke keeps the order; not found returns the same component; without strokes the component stays', () {
      final c = _brush();
      final next = c.removeStroke(_s2);
      expect(next.strokes.map((s) => s.id), [_s1, _s3]);
      expect(identical(next.strokes[0], c.strokes[0]), isTrue);
      expect(identical(c.removeStroke(const NodeId('s_x')), c), isTrue);
      final none = next.removeStroke(_s1).removeStroke(_s3);
      expect(none.strokes, isEmpty);
      expect(none.id, _c);
    });
  });

  group('changing and deleting a stroke', () {
    late Directory dir;
    late ProviderContainer c;

    setUp(() async {
      SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
      SourceProbe.debugClear();
      SourceProbe.debugOverride = (_) async => _grid;
      dir = await Directory.systemTemp.createTemp('lightkiln_stroke_edits_');
      c = ProviderContainer(
        overrides: [
          activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        ],
      );
      c.listen(documentProvider, (_, _) {});
      addTearDown(() async {
        SourceProbe.debugOverride = null;
        c.dispose();
        await dir.delete(recursive: true);
      });
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
      c.read(selectShotProvider)(c.read(shotsNotifierProvider.notifier).shotByPath(path)!);
      c.read(documentProvider.notifier).apply((d) => d.addLocal(_local(_brush())));
    });

    DocumentState st() => c.read(documentProvider);
    LocalAdjustmentActions actions() => LocalAdjustmentActions.reading(c.read);
    List<double> radii() => [for (final s in _brushOf(st().doc!).strokes) s.radius];

    test('without a drag: one history step named after the change, and other strokes and fields stay', () {
      final before = st().doc!, n = st().history.length;
      actions().editStroke(_l, _c, _s2, (s) => s.copyWith(radius: 35));
      expect(radii(), [20, 35, 20]);
      expect(st().history, hasLength(n + 1));
      expect(st().history.last.labelKeys, ['localStrokeEdit']);
      final now = _brushOf(st().doc!), was = _brushOf(before);
      expect(identical(now.strokes[0], was.strokes[0]), isTrue);
      expect(now.strokes[1], was.strokes[1].copyWith(radius: 35));
    });

    test('several changes in one slider drag are one history step; undo returns to before the drag and redo brings it back', () {
      final n = st().history.length;
      final drag = c.read(isUserDraggingSliderProvider.notifier);
      drag.set(true);
      for (final r in [22.0, 30.0, 40.0]) {
        actions().editStroke(_l, _c, _s1, (s) => s.copyWith(radius: r));
      }
      expect(st().history, hasLength(n));
      expect(radii(), [40, 20, 20]);
      drag.set(false);
      expect(st().history, hasLength(n + 1));
      c.read(documentProvider.notifier).undo();
      expect(radii(), [20, 20, 20]);
      c.read(documentProvider.notifier).redo();
      expect(radii(), [40, 20, 20]);
    });

    test('a missing stroke, component or adjustment, or a change without effect, returns the same document and adds no history', () {
      final before = st().doc!, n = st().history.length;
      actions().editStroke(_l, _c, const NodeId('s_x'), (s) => s.copyWith(radius: 99));
      actions().editStroke(_l, const NodeId('c_x'), _s1, (s) => s.copyWith(radius: 99));
      actions().editStroke(const NodeId('l_x'), _c, _s1, (s) => s.copyWith(radius: 99));
      actions().editStroke(_l, _c, _s1, (s) => s);
      actions().deleteStroke(_l, _c, const NodeId('s_x'));
      expect(identical(st().doc, before), isTrue);
      expect(st().history, hasLength(n));
    });

    test('deleting a stroke is one history step named after it, the component stays when the last stroke goes, and undo brings it back', () {
      final n = st().history.length;
      actions().deleteStroke(_l, _c, _s2);
      expect(_brushOf(st().doc!).strokes.map((s) => s.id), [_s1, _s3]);
      expect(st().history, hasLength(n + 1));
      expect(st().history.last.labelKeys, ['localStrokeDelete']);
      actions().deleteStroke(_l, _c, _s1);
      actions().deleteStroke(_l, _c, _s3);
      expect(_brushOf(st().doc!).strokes, isEmpty);
      expect(st().doc!.localById(_l)!.components, hasLength(1));
      c.read(documentProvider.notifier).undo();
      expect(_brushOf(st().doc!).strokes.map((s) => s.id), [_s3]);
    });
  });

  group('saving', () {
    Map<String, dynamic> json(SidecarV2 f) => jsonDecode(utf8.decode(encodeV2Bytes(f))) as Map<String, dynamic>;
    Map<String, dynamic> strokeJson(SidecarV2 f, int i) =>
        (json(f)['document']['locals'][0]['components'][0]['strokes'][i]) as Map<String, dynamic>;

    test('unknown fields stay with a changed stroke: only the radius differs in the file', () {
      final odd = _stroke(
        _s2,
        150,
        extras: JsonExtras(const {'futureField': 7}, {
          'pressure': JsonExtras(const {'futureCurve': 'x'}),
        }),
      );
      SidecarV2 file(BrushComponent c) => SidecarV2(
        document: EditDocument(source: kSampleSource, locals: [_local(c)]),
        writer: kTestWriter,
      );
      final c0 = _brush([_stroke(_s1, 50), odd]);
      final before = strokeJson(file(c0), 1);
      final after = strokeJson(file(c0.replaceStroke(_s2, odd.copyWith(radius: 33))), 1);
      expect(before['futureField'], 7);
      expect((before['pressure'] as Map)['futureCurve'], 'x');
      expect(after, {...before, 'radius': 33});
      expect(after.keys.toList(), before.keys.toList());
    });

    test('the same stroke in a snapshot does not change: save, load and save give identical bytes, and restoring the old values gives the old file', () {
      final old = _brush();
      HistorySnapshot snap(int day) => HistorySnapshot(
        label: 'd$day',
        at: DateTime.utc(2026, 1, day),
        fromRevision: day,
        locals: [_local(old)],
      );
      final doc0 = EditDocument(
        source: kSampleSource,
        locals: [_local(old)],
        snapshots: {const NodeId('h_1'): snap(1), const NodeId('h_2'): snap(2)},
      );
      EditDocument scaled(EditDocument d, double k) => d.updateLocal(
        _l,
        (l) => l.updateComponent(_c, (c) {
          final b = c as BrushComponent, s = b.strokeById(_s2)!;
          return b.replaceStroke(_s2, s.copyWith(radius: s.radius * k));
        }),
      );
      final doc1 = scaled(doc0, 2);
      final bytes = encodeV2Bytes(SidecarV2(document: doc1, writer: kTestWriter));
      final back = decodeV2Bytes(bytes);
      expect(encodeV2Bytes(back), bytes);
      expect(back.document, doc1);
      expect(_brushOf(back.document).strokes[1].radius, 40);
      for (final s in back.document.snapshots.values) {
        final inSnap = (s as HistorySnapshot).locals.single.components.single as BrushComponent;
        expect(inSnap.strokes[1].radius, 20, reason: 'a snapshot is the document of its time');
        expect(inSnap.strokes[1], old.strokes[1]);
      }
      // 200 % and then 50 % returns to the original value.
      final doc2 = scaled(doc1, 0.5);
      expect(doc2, doc0);
      expect(
        encodeV2Bytes(SidecarV2(document: doc2, writer: kTestWriter)),
        encodeV2Bytes(SidecarV2(document: doc0, writer: kTestWriter)),
      );
    });
  });
}
