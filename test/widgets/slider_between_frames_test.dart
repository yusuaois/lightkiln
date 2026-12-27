// While a frame takes long, several drags can arrive before the panel is built again. Each one must
// change the parameters as they are then, not as they were at the last build, or it takes back the
// one before.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/models/watermark_config.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/horizontal_adjustment_panel.dart';

import '../helpers/develop_harness.dart';

void main() {
  for (final tool in [
    DevelopTool.light,
    DevelopTool.color,
    DevelopTool.hsl,
    DevelopTool.detail,
    DevelopTool.lens,
    DevelopTool.watermark,
  ]) {
    testWidgets('${tool.name}: two sliders dragged before the next frame both keep their value', (tester) async {
      final h = await DevelopHarness.pump(tester);
      if (tool == DevelopTool.watermark) h.c.read(watermarkConfigProvider.notifier).set(const WatermarkConfig(enabled: true));
      h.c.read(developToolProvider.notifier).set(tool);
      await h.settle();
      final sliders = find.descendant(of: find.byType(HorizontalAdjustmentPanel), matching: find.byType(Slider)).hitTestable();
      List<double> values() => [for (final s in tester.widgetList<Slider>(sliders)) s.value];

      final before = values();
      expect(before.length, greaterThan(1));
      final last = before.length - 1;
      for (final i in [0, last]) {
        final g = await tester.startGesture(tester.getCenter(sliders.at(i)));
        // Where the page scrolls, the first move only decides that this is not a scroll.
        await g.moveBy(const Offset(30, 0));
        await g.moveBy(const Offset(30, 0));
        await g.up();
      }
      await h.settle();
      final after = values();
      expect(after[0], isNot(before[0]));
      expect(after[last], isNot(before[last]));
      expect([for (var i = 1; i < last; i++) after[i]], [for (var i = 1; i < last; i++) before[i]]);
      await h.finish();
    });
  }
}
