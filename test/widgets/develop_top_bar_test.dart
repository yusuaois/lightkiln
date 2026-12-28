// The top bar of the wide layouts has a button for the export queue while the queue is not empty,
// with the number of unfinished photos. On iOS there is none for the camera.
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lightkiln/core/models/export_config.dart';
import 'package:lightkiln/core/models/export_job.dart';
import 'package:lightkiln/render/export/exporter.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/develop_top_bar.dart';
import 'package:lightkiln/widgets/export/export_queue_panel.dart';

import '../helpers/develop_harness.dart';
import '../helpers/translations.dart';

ExportJob _job(String id, ExportJobStatus status) => ExportJob(
  id: id,
  inputPath: '/x/$id.jpg',
  displayName: '$id.jpg',
  document: null,
  config: const ExportConfig(
    format: ExportFormat.jpeg,
    jpegQuality: 90,
    filenameTemplate: '{name}',
    outputDir: '/out',
    writeExif: true,
  ),
  seq: 1,
  status: status,
);

void main() {
  setUp(() => loadTranslations('en-US'));

  for (final (name, size) in const [('desktop', Size(1400, 900)), ('phone, landscape', Size(902, 406))]) {
    testWidgets('$name: a button for the export queue while it has photos', (tester) async {
      final h = await DevelopHarness.pump(tester, size: size);
      final button = find.descendant(of: find.byType(DevelopTopBar), matching: find.byIcon(Icons.pending_actions_rounded));
      Future<void> queue(List<ExportJob> jobs) async {
        // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
        h.c.read(exportQueueProvider.notifier).state = jobs;
        await h.settle();
      }

      expect(button, findsNothing);
      await queue([
        _job('a', ExportJobStatus.running),
        _job('b', ExportJobStatus.queued),
        _job('c', ExportJobStatus.failed),
      ]);
      expect(find.ancestor(of: button, matching: find.widgetWithText(Badge, '2')), findsOneWidget);
      await tester.tap(button);
      await h.settle();
      expect(find.byType(ExportQueuePanel), findsOneWidget);
      Navigator.of(tester.element(find.byType(ExportQueuePanel))).pop();
      await h.settle();

      await queue([_job('c', ExportJobStatus.failed)]);
      expect(button, findsOneWidget);
      expect(find.ancestor(of: button, matching: find.byType(Badge)), findsNothing);
      await queue([]);
      expect(button, findsNothing);
      await h.finish();
    });
  }

  testWidgets('iOS cannot connect to a camera, but can watch a folder', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      final h = await DevelopHarness.pump(tester, size: const Size(1400, 900));
      expect(find.byIcon(Icons.photo_camera_outlined), findsNothing);
      expect(find.byIcon(Icons.cable_rounded), findsOneWidget);
      await h.finish();
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
