// The local tint goes in the same direction as the global one: positive is more magenta. The stored
// value stays as it was, so that older documents look the same, and only the slider is reversed.
import 'dart:ui' as ui;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/registry/local_params.dart';
import 'package:lightkiln/render/graph/v2/doc_executor.dart';
import 'package:lightkiln/render/graph/v2/doc_lod.dart';
import 'package:lightkiln/render/graph/v2/doc_purposes.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/develop_harness.dart';
import '../helpers/doc_v2_samples.dart';
import '../helpers/render_helpers.dart';
import '../helpers/translations.dart';

const _id = NodeId('a');
const _whole = LuminanceRangeComponent(id: NodeId('m'), op: MaskOp.add, curve: LumCustomCurve(lo: 0, hi: 1));

void main() {
  setUp(() => loadTranslations('zh-CN'));

  testWidgets('the value on the slider and the stored value have opposite signs, and 0 is 0', (tester) async {
    final h = await DevelopHarness.pump(tester);
    h.c.read(documentProvider.notifier).apply((d) => d.copyWith(locals: [localOf('a', [_whole], const {'tint': 30})]));
    h.c.read(selectedLocalIdProvider.notifier).set(_id);
    h.c.read(developToolProvider.notifier).set(DevelopTool.local);
    await h.settle();
    MiniSlider slider() => tester.widget(find.byWidgetPredicate((w) => w is MiniSlider && w.label == '色调'));
    double stored() => h.c.read(documentProvider).doc!.locals.single.paramValues!.valueOf('tint', neutral: 0);
    expect(slider().value, -30);
    slider().onChanged!(12);
    await h.settle();
    expect(stored(), -12);
    expect(slider().value, 12);
    slider().onChanged!(0);
    await h.settle();
    expect(stored(), 0);
    expect(slider().value.isNegative, isFalse);
    await h.finish();
  });

  test('in the picture: both the global and the local slider go to magenta on the right and to green on the left', () async {
    final shaders = await loadShaderRegistry();
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawPaint(Paint()..color = const Color(0xFF808080));
    final photo = await recorder.endRecording().toImage(60, 40);
    addTearDown(photo.dispose);
    const source = SourceInfo(60, 40);
    final tint = localParamDefByKey['tint']!;

    /// How much green exceeds the mean of red and blue.
    Future<double> green(EditDocument doc) async {
      final result = await DocRenderExecutor(shaders).render(
        DocRenderRequest(
          document: doc,
          purpose: DocPurpose.colorPicker,
          source: CanonicalSource(photo, source),
          outputLod: wholeImageLod(doc, DocPurpose.colorPicker, 60),
        ),
      );
      final bytes = (await result.image.toByteData())!;
      result.image.dispose();
      final [r, g, b] = [for (var c = 0; c < 3; c++) bytes.getUint8((20 * 60 + 30) * 4 + c)];
      return g - (r + b) / 2;
    }

    for (final v in [50.0, -50.0]) {
      final global = await green(EditDocument(source: source, develop: DevelopParams(tint: v)));
      final local = await green(EditDocument(source: source, locals: [localOf('a', [_whole], {'tint': tint.onSlider(v)})]));
      expect(global * v, isNegative, reason: '$v: $global');
      expect(local * v, isNegative, reason: '$v: $local');
    }
  });
}
