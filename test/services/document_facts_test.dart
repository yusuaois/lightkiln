import 'dart:collection';

import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/geometry_chain.dart';
import 'package:lightkiln/core/models/rgb_curves.dart';
import 'package:lightkiln/core/models/tone_curve.dart';
import 'package:lightkiln/services/debug/document_facts.dart';

import '../helpers/document_samples.dart';

class _Damaged extends ListBase<LocalAdjustment> {
  @override
  int get length => throw StateError('damaged');
  @override
  set length(int value) {}
  @override
  LocalAdjustment operator [](int index) => throw StateError('damaged');
  @override
  void operator []=(int index, LocalAdjustment value) {}
}

void main() {
  const source = SourceInfo(6000, 4000);

  test('a photo without edits', () {
    expect(describeEdits(null), 'no edits');
    expect(describeEdits(const EditDocument(source: source)), 'no edits');
  });

  test('lists the changed settings, without the names of LUTs', () {
    const document = EditDocument(
      source: source,
      develop: DevelopParams(
        exposure: 0.5,
        temperature: 6200,
        lutNameA: 'Holiday',
        curves: RgbCurves(master: ToneCurve([Offset2(0, 0.1), Offset2(1, 1)])),
      ),
      geometry: DocumentGeometry(crop: CropBox(width: 0.5, height: 0.5)),
      output: OutputParams(srEnabled: true),
    );
    expect(describeEdits(document), 'exposure 0.50, temperature 6200, lutNameA, curves, crop, super-resolution');
  });

  test('counts local adjustments and strokes', () {
    final document = sampleDocument();
    final brushes = document.locals.expand((l) => l.components).whereType<BrushComponent>().expand((b) => b.strokes);
    final retouch = document.retouch.layers.expand((l) => l.strokes);
    expect(brushes, isNotEmpty);
    expect(retouch, isNotEmpty);
    expect(
      describeEdits(document),
      allOf(
        contains('${document.locals.length} local adjustments with ${brushes.length} strokes'),
        contains('${retouch.length} retouch strokes'),
      ),
    );
  });

  test('a document that cannot be described gives a line all the same', () {
    expect(describeEdits(EditDocument(source: source, locals: _Damaged())), 'edits unknown: Bad state: damaged');
  });
}
