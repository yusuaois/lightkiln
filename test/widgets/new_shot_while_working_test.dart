// A new photo or a change of the photo in the middle of work on the real develop screen. The stroke
// being painted stays on this photo, and the crop is not written to another one.
import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/models/crop_params.dart';
import 'package:lightkiln/core/models/v1_document_interop.dart';
import 'package:lightkiln/screens/develop_screen.dart';
import 'package:lightkiln/state/providers.dart';

import '../helpers/develop_harness.dart';
import '../helpers/fake_viewport.dart';

const _id = NodeId('l_a'), _comp = NodeId('c_a');

class _Viewport extends FakeViewport {
  @override
  void attachBase() {}

  @override
  void detachBase() {}
}

void main() {
  /// The camera sends a photo. Waits until it is in the list, not until it is shown.
  Future<String> arrive(DevelopHarness h) async {
    final path = p.join(p.dirname(h.a), 'new.jpg');
    final shots = h.c.read(shotsNotifierProvider.notifier);
    await h.tester.runAsync(() async {
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      unawaited(shots.onNewShot(File(path)));
      while (shots.shotByPath(path) == null) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    await h.tester.pump();
    return path;
  }

  EditDocument? docOf(DevelopHarness h, String path) =>
      h.c.read(shotsNotifierProvider.notifier).shotByPath(path)!.document;

  int strokes(EditDocument? doc) => [
    for (final l in doc?.locals ?? const <LocalAdjustment>[])
      for (final c in l.components.whereType<BrushComponent>()) ...c.strokes,
  ].length;

  testWidgets('new photo during a stroke: this stroke and the one right after it are on this photo, and the change comes one full second after the release', (tester) async {
    final h = await DevelopHarness.pump(tester, viewport: _Viewport.new);
    h.c.read(documentProvider.notifier).apply(
      (d) => d.copyWith(
        locals: [
          LocalAdjustment(
            id: _id,
            components: const [BrushComponent(id: _comp)],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    h.c.read(selectedLocalIdProvider.notifier).set(_id);
    h.c.read(developToolProvider.notifier).set(DevelopTool.local);
    await h.settle();

    Future<void> paint(double dy, [Future<void> Function()? midway]) async {
      final at = h.rect.center + Offset(0, dy);
      final g = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await g.addPointer(location: at);
      await g.down(at);
      for (var i = 0; i < 8; i++) {
        if (i == 4) await midway?.call();
        await g.moveBy(const Offset(12, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await g.up();
      await tester.pump(const Duration(milliseconds: 16));
      await g.removePointer();
    }

    late final String fresh;
    await paint(0, () async => fresh = await arrive(h));
    expect(h.c.read(activeShotPathProvider), h.a);
    expect(strokes(docOf(h, h.a)), 1);
    await tester.pump(const Duration(milliseconds: 300));
    await paint(60);
    expect(h.c.read(activeShotPathProvider), h.a);
    expect(strokes(docOf(h, h.a)), 2);

    await tester.pump(const Duration(seconds: 1));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    expect(h.c.read(activeShotPathProvider), fresh);
    expect(strokes(docOf(h, h.a)), 2);
    expect(strokes(docOf(h, fresh)), 0);
    await h.finish();
  });

  group('while cropping', () {
    const draft = CropParams(x: 0.25, y: 0.25, width: 0.5, height: 0.5);
    late DevelopHarness h;

    WidgetRef ref() => h.tester.element(find.byType(DevelopScreen)) as WidgetRef;

    Future<void> open(WidgetTester tester) async {
      h = await DevelopHarness.pump(tester);
      enterCropMode(ref());
      h.c.read(cropDraftProvider.notifier).update(draft);
      await h.settle();
      expect(h.c.read(cropEditModeProvider), isTrue);
    }

    testWidgets('new photo: stays on this one, and applying writes to it', (tester) async {
      await open(tester);
      final fresh = await arrive(h);
      expect(h.c.read(activeShotPathProvider), h.a);
      expect(h.c.read(cropEditModeProvider), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await h.settle();
      expect(docOf(h, h.a)!.geometry.cropParams, draft);
      expect(docOf(h, fresh)?.geometry.cropParams.isIdentity ?? true, isTrue);
      expect(h.c.read(activeShotPathProvider), h.a);
      await h.finish();
    });

    testWidgets('change to another photo: the crop closes, and applying before the panel has closed writes nothing', (tester) async {
      await open(tester);
      final before = docOf(h, h.a);
      h.c.read(selectShotProvider)(h.c.read(shotsNotifierProvider.notifier).shotByPath(h.b)!);
      expect(h.c.read(cropEditModeProvider), isFalse);
      final docB = h.c.read(documentProvider).doc;
      commitCrop(ref());
      expect(identical(docOf(h, h.a), before), isTrue);
      expect(h.c.read(documentProvider).path, h.b);
      expect(identical(h.c.read(documentProvider).doc, docB), isTrue);
      expect(h.c.read(documentProvider).history, hasLength(1));
      await h.finish();
    });
  });
}
