// Preview of the watermark border: it appears only on the watermark page, the line of text on the
// border is laid out as in the export, and the export dialog says that it will be included.
import 'package:lightkiln/core/models/watermark_config.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/render/export/watermark_exporter.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/export/export_dialog.dart';
import 'package:lightkiln/widgets/preview/watermark_preview.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'dart:ui' as ui;

import '../helpers/develop_harness.dart';
import '../helpers/translations.dart';

void main() {
  setUp(() => loadTranslations('zh-CN'));

  const on = WatermarkConfig(
    enabled: true,
    backgroundType: BackgroundType.solidColor,
    exifMode: ExifMode.custom,
  );

  Future<DevelopHarness> open(WidgetTester tester, WatermarkConfig config, {DevelopTool tool = DevelopTool.watermark}) async {
    final h = await DevelopHarness.pump(tester);
    h.c.read(watermarkConfigProvider.notifier).set(config);
    h.c.read(developToolProvider.notifier).set(tool);
    await h.settle();
    return h;
  }

  testWidgets('on: the version with the border is visible only on the watermark page', (tester) async {
    final h = await open(tester, on, tool: DevelopTool.light);
    expect(find.byType(WatermarkPreview), findsNothing);
    h.c.read(developToolProvider.notifier).set(DevelopTool.watermark);
    await h.settle();
    expect(find.byType(WatermarkPreview), findsOneWidget);
    h.c.read(watermarkConfigProvider.notifier).set(on.copyWith(enabled: false));
    await h.settle();
    expect(find.byType(WatermarkPreview), findsNothing);
  });

  for (final (what, text) in [('one line', 'Lightkiln 50mm'), ('does not fit', '写得很长的一行字 ' * 60)]) {
    testWidgets('text is laid out as in the export and does not follow the font size and theme of the UI: $what', (tester) async {
      final config = on.copyWith(customExifText: text);
      await open(tester, config);
      final line = find.descendant(of: find.byType(WatermarkPreview), matching: find.byType(RichText));
      final shown = tester.renderObject<RenderParagraph>(line);
      final exported = WatermarkExporter.textParagraph(text.trim(), config, 1)
        ..layout(ui.ParagraphConstraints(width: shown.constraints.maxWidth));
      addTearDown(exported.dispose);
      expect(shown.size.height, closeTo(exported.height, 0.01));
      expect(exported.numberOfLines, what == 'one line' ? 1 : 2);

      // Vertically centered in the info area: the same distance to the bottom of the photo and to
      // the bottom border of the canvas.
      final area = tester.renderObject<RenderBox>(find.ancestor(of: line, matching: find.byType(Padding)).first);
      final top = shown.localToGlobal(Offset.zero, ancestor: area).dy;
      expect(top, closeTo((area.size.height - shown.size.height) / 2, 0.01));
    });
  }

  testWidgets('shooting info switched off: no line of text', (tester) async {
    await open(tester, on.copyWith(customExifText: 'should not appear', showExif: false));
    expect(find.descendant(of: find.byType(WatermarkPreview), matching: find.byType(RichText)), findsNothing);
  });

  testWidgets('the readout of the photo size is a percentage', (tester) async {
    await open(tester, on.copyWith(imageScale: 0.85));
    expect(find.text('85%'), findsOneWidget);
  });

  testWidgets('export dialog: says so when the watermark is on', (tester) async {
    for (final watermark in [true, false]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showExportDialog(
                context,
                tasks: const [ExportTask(path: 'a.jpg', document: null, filename: 'a.jpg')],
                initialFormat: ExportFormat.png,
                initialQuality: 90,
                initialTemplate: '{name}',
                withWatermark: watermark,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.textContaining('已启用水印边框'), watermark ? findsOneWidget : findsNothing);
      Navigator.of(tester.element(find.byType(AlertDialog))).pop();
      await tester.pumpAndSettle();
    }
  });
}
