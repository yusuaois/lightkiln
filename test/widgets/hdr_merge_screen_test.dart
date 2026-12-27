// HDR merge of a multi-selection: the saved result is added to the list; when it cannot be done, it
// gives the reason and leaves no file.
import 'dart:io';

import 'package:lightkiln/core/geometry/source_info.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import '../helpers/develop_harness.dart';
import '../helpers/hdr_scenes.dart';

void main() {
  /// Selects [paths], taps the merge button and waits for the message [notice]. Null means no
  /// message, and the dialog closing ends it. [answer]: it asks whether to continue, and the button
  /// with this text is tapped. [probe]: the size known without decoding.
  Future<void> merge(
    WidgetTester tester,
    DevelopHarness h,
    List<String> paths,
    String? notice, {
    String? answer,
    SourceInfo? Function(String path)? probe,
  }) async {
    final selection = h.c.read(exportSelectionNotifierProvider.notifier);
    selection.toggleMode();
    selection.selectAll(paths);
    await h.settle();
    // The open photo was recorded with the size of the fake, so forget it.
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (path) async => probe?.call(path);
    await tester.tap(find.byIcon(Icons.hdr_on));
    await tester.pump();
    if (answer != null) {
      await h.until(() => find.text('hdrMergeUnaligned').evaluate().isNotEmpty);
      await tester.tap(find.text(answer));
    }
    if (notice != null) await h.until(() => find.widgetWithText(SnackBar, notice).evaluate().isNotEmpty);
    await h.settle();
    expect(find.byType(AlertDialog), findsNothing);
  }

  Set<String> listed(DevelopHarness h) => {for (final s in h.c.read(shotsNotifierProvider)) p.basename(s.path)};

  testWidgets('the merged photo is added to the list; when one does not match it asks first, and nothing is left if the user stops', (tester) async {
    const w = 160, h0 = 120;
    final h = await DevelopHarness.pump(tester);
    final dir = p.dirname(h.a);
    // Taken at another place.
    final stranger = texture(w, h0, toScene: translation(5000, 9000), gain: 0.45);
    for (final (name, second, answer) in [
      ('x', texture(w, h0, gain: 0.45), null),
      ('y', stranger, 'cancel'),
      ('z', stranger, 'hdrMergeAnyway'),
    ]) {
      final paths = [p.join(dir, '$name.png'), p.join(dir, '${name}2.png')];
      await tester.runAsync(() async {
        for (final (i, gray) in [texture(w, h0), second].indexed) {
          final image = img.Image.fromBytes(width: w, height: h0, bytes: tinted(gray).buffer, numChannels: 4);
          File(paths[i]).writeAsBytesSync(img.encodePng(image));
        }
        await h.c.read(shotsNotifierProvider.notifier).addFiles(paths);
      });
      final stopped = answer == 'cancel';
      await merge(tester, h, paths, stopped ? null : 'hdrMergeComplete', answer: answer);
      if (!stopped) await h.until(() => listed(h).contains('${name}_HDR.png'));
      // A finished merge leaves multi-select. Without one, the photos stay selected.
      final selection = h.c.read(exportSelectionNotifierProvider);
      expect(selection.multiSelectMode, stopped);
      expect(selection.selectedPaths, stopped ? paths.toSet() : isEmpty);
      if (stopped) h.c.read(exportSelectionNotifierProvider.notifier).toggleMode();
      await tester.pump(const Duration(seconds: 5));
      await h.settle();
    }
    final names = {'a.jpg', 'b.jpg', 'x.png', 'x2.png', 'x_HDR.png', 'y.png', 'y2.png', 'z.png', 'z2.png', 'z_HDR.png'};
    expect(listed(h), names);
    expect({for (final e in Directory(dir).listSync()) p.basename(e.path)}, names);
    await h.finish();
  });

  testWidgets('import mode "RAW only": the merged photo is added to the list all the same', (tester) async {
    const w = 160, h0 = 120;
    final h = await DevelopHarness.pump(tester);
    final dir = p.dirname(h.a);
    final paths = [p.join(dir, 'x.png'), p.join(dir, 'x2.png')];
    await tester.runAsync(() async {
      for (final (i, gray) in [texture(w, h0), texture(w, h0, gain: 0.45)].indexed) {
        final image = img.Image.fromBytes(width: w, height: h0, bytes: tinted(gray).buffer, numChannels: 4);
        File(paths[i]).writeAsBytesSync(img.encodePng(image));
      }
      await h.c.read(shotsNotifierProvider.notifier).addFiles(paths);
      await h.c.read(importModeProvider.notifier).set(ImportMode.rawOnly);
      await h.c.read(shotsNotifierProvider.notifier).addFiles([p.join(dir, 'c.jpg')]);
    });
    expect(listed(h), {'a.jpg', 'b.jpg', 'x.png', 'x2.png'}, reason: 'imports are filtered as before');
    await merge(tester, h, paths, 'hdrMergeComplete');
    await h.until(() => listed(h).contains('x_HDR.png'));
    await tester.pump(const Duration(seconds: 5));
    await h.finish();
  });

  testWidgets('different sizes, or cannot be decoded: gives the reason, and the list does not change', (tester) async {
    final h = await DevelopHarness.pump(tester);
    for (final (bSize, notice) in [
      (const SourceInfo(40, 60), 'hdrMergeSizeMismatch'),
      (const SourceInfo(60, 40), 'hdrMergeDecodeFailed'),
    ]) {
      await merge(tester, h, [h.a, h.b], notice, probe: (path) => path == h.a ? const SourceInfo(60, 40) : bSize);
      expect(listed(h), {'a.jpg', 'b.jpg'});
      h.c.read(exportSelectionNotifierProvider.notifier).toggleMode();
      await tester.pump(const Duration(seconds: 5));
      await h.settle();
    }
    expect([for (final e in Directory(p.dirname(h.a)).listSync()) p.basename(e.path)]..sort(), ['a.jpg', 'b.jpg']);
    await h.finish();
  });
}
