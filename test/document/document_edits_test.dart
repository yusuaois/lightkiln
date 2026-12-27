// Common edits of a document (document_edits.dart) and the conversion from and to the v1 global
// parameters and local adjustments (v1_document_interop.dart, v1_locals.dart). The UI changes
// documents only through them.
import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/core/models/adjustment_params.dart';
import 'package:lightkiln/core/models/crop_params.dart';
import 'package:lightkiln/core/models/local_adjustment.dart' as v1;
import 'package:lightkiln/core/models/mask_shape.dart' as v1;
import 'package:lightkiln/core/registry/registry.dart';
import 'package:lightkiln/persistence/migrations/v1_locals.dart';
import 'package:lightkiln/core/models/v1_document_interop.dart';
import 'package:flutter_test/flutter_test.dart';

const _src = SourceInfo(600, 400);

LocalAdjustment _local(String id, {List<MaskComponent> components = const []}) =>
    LocalAdjustment(
      id: NodeId(id),
      components: components,
      effect: ParamsEffect(LocalParamValues(const {})),
    );

RetouchStroke _clone(String id) => RetouchStroke(
  stroke: Stroke(
    id: NodeId(id),
    radius: 10,
    points: StrokePoints.fromVecs(const [Vec2(10, 10), Vec2(20, 10)]),
  ),
  toolId: 'clone',
  toolVersion: 1,
  data: const OffsetToolData(Vec2(5, 0)),
);

void main() {
  group('local adjustments', () {
    test('updateLocal replaces only that item and shares the rest, and returns the same document when it is not found', () {
      final a = _local('l_a'), b = _local('l_b');
      final doc = EditDocument(source: _src, locals: [a, b]);
      final next = doc.updateLocal(const NodeId('l_b'), (l) => l.copyWith(amount: 0.5));
      expect(identical(next.locals[0], a), isTrue);
      expect(next.locals[1].amount, 0.5);
      expect(identical(doc.updateLocal(const NodeId('l_x'), (l) => l), doc), isTrue);
    });

    test('withParam drops neutral values from the sparse map', () {
      final l = _local('l_a').withParam('exposure', 1.5);
      expect(l.paramValues!.values, {'exposure': 1.5});
      expect(l.withParam('exposure', 0).paramValues!.isNeutral, isTrue);
    });

    test('components: add, remove, change, and edits of the header', () {
      const g = LinearGradientComponent(
        id: NodeId('c_g'),
        start: Vec2(0, 0),
        end: Vec2(0, 100),
      );
      var l = _local('l_a').addComponent(g);
      l = l.updateComponent(const NodeId('c_g'), (c) => c.withHeader(op: MaskOp.subtract));
      expect(l.components.single.op, MaskOp.subtract);
      expect((l.components.single as LinearGradientComponent).end, const Vec2(0, 100));
      expect(l.removeComponent(const NodeId('c_g')).components, isEmpty);
    });
  });

  group('retouch layers', () {
    test('a stroke is added to the last layer, or to a new one when there is none', () {
      var doc = const EditDocument(source: _src);
      doc = doc.appendRetouchStroke(_clone('s_1'), newLayerId: const NodeId('r_1'));
      expect(doc.retouch.layers.single.id, const NodeId('r_1'));
      doc = doc.appendRetouchStroke(_clone('s_2'));
      expect(doc.retouch.layers.single.strokes.map((s) => s.id.value), ['s_1', 's_2']);
      expect(doc.retouchStrokes.length, 2);
    });

    test('replace, and remove by condition', () {
      var doc = const EditDocument(source: _src)
          .appendRetouchStroke(_clone('s_1'))
          .appendRetouchStroke(_clone('s_2'));
      final heal = RetouchStroke(
        stroke: _clone('s_2').stroke,
        toolId: 'heal',
        toolVersion: 1,
        data: const OffsetToolData(Vec2(1, 1)),
      );
      doc = doc.replaceRetouchStroke(const NodeId('s_2'), heal);
      expect(doc.retouchStrokes.last.toolId, 'heal');
      doc = doc.removeRetouchStrokesWhere((s) => s.toolId == 'clone');
      expect(doc.retouchStrokes.map((s) => s.id.value), ['s_2']);
      // A layer that becomes empty is kept.
      final empty = doc.removeRetouchStrokesWhere((_) => true);
      expect(empty.retouch.layers.single.strokes, isEmpty);
    });
  });

  group('v1 global parameters', () {
    test('v1Global → withV1Global round trip leaves local adjustments and retouch layers alone', () {
      final doc = EditDocument(
        source: _src,
        develop: const DevelopParams(exposure: 0.7, lutNameA: 'x', lutIntensityA: 0.4),
        geometry: const DocumentGeometry(
          orient: OrientGeometry(quarterTurns: 1, straighten: 3),
          crop: CropBox(x: 0.1, y: 0.2, width: 0.5, height: 0.6),
        ),
        output: const OutputParams(srEnabled: true),
        locals: [_local('l_a')],
      ).appendRetouchStroke(_clone('s_1'));
      final v = doc.v1Global;
      expect(v.lutIntensity, 0.4);
      expect(v.crop, const CropParams(x: 0.1, y: 0.2, width: 0.5, height: 0.6, orientation: 1, straighten: 3));
      expect(v.locals, isEmpty);
      expect(identical(doc.withV1Global(v), doc), isTrue);

      final changed = doc.withV1Global(v.copyWith(exposure: -1, crop: CropParams.identity));
      expect(changed.develop.exposure, -1);
      expect(changed.develop.lutNameA, 'x');
      expect(changed.geometry.orient, OrientGeometry.none);
      expect(identical(changed.locals, doc.locals), isTrue);
      expect(identical(changed.retouch, doc.retouch), isTrue);
    });

    test('AdjustmentParams.toDevelop takes only the global fields', () {
      const p = AdjustmentParams(exposure: 1, lutIntensity: 0.3, sharpenAmount: 20);
      final d = p.toDevelop();
      expect((d.exposure, d.lutIntensityA, d.sharpenAmount), (1.0, 0.3, 20.0));
    });

    test('a v1 local adjustment (normalized output) is converted to C with the current geometry and gets a new id', () {
      // Rotated by 90°: the output is 400×600, and a vertical gradient on the output is horizontal
      // in C.
      const doc = EditDocument(
        source: _src,
        geometry: DocumentGeometry(orient: OrientGeometry(quarterTurns: 1)),
      );
      const v1Local = v1.LocalAdjustment(
        id: 'ai_1',
        name: 'AI',
        mask: v1.LinearGradientMask(startX: 0.5, startY: 0, endX: 0.5, endY: 0.5),
      );
      final a = convertV1Locals(doc, [v1Local]);
      final b = convertV1Locals(doc, [v1Local]);
      final g = a.single.components.single as LinearGradientComponent;
      // Output (200, 0) and (200, 300) mapped to C. Clockwise by 90°, the x of C is the y of the
      // output.
      final chain = doc.chain;
      expect(chain.toOutput(g.start)!.x, closeTo(200, 1e-6));
      expect(chain.toOutput(g.start)!.y, closeTo(0, 1e-6));
      expect(chain.toOutput(g.end)!.y, closeTo(300, 1e-6));
      expect(a.single.id, isNot(b.single.id));
      expect(a.single.components.single.id, isNot(b.single.components.single.id));
      expect(localDisplayName(a, 0).literal, 'AI');
    });
  });
}
