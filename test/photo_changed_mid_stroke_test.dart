// The photo changes in the middle of a stroke. Normally it does not while the hand is down (see
// [ShotsNotifier]), so the test changes it directly. After the release both photos are unchanged
// and the trace on screen is gone. Without a change the stroke is committed as usual.
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/retouch/retouch_overlay.dart';
import 'package:lightkiln/retouch/retouch_tool_state.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_mask_overlay.dart';

import 'helpers/fake_viewport.dart';

const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);
const _local = NodeId('l_a');

/// Both photos have the same local adjustment, as after a batch sync, so a stroke written to the
/// wrong photo would find a place there.
EditDocument _withLocal(EditDocument doc) => doc.copyWith(
  locals: [
    LocalAdjustment(
      id: _local,
      components: const [BrushComponent(id: NodeId('c_a'))],
      effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
    ),
  ],
);

void main() {
  late ProviderContainer c;
  late FakeViewport vp;
  late String a, b;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    addTearDown(() => SourceProbe.debugOverride = null);
    final dir = Directory.systemTemp.createTempSync('lightkiln_mid_stroke_');
    addTearDown(() => dir.deleteSync(recursive: true));
    a = p.join(dir.path, 'a.jpg');
    b = p.join(dir.path, 'b.jpg');
    for (final path in [a, b]) {
      File(path).writeAsBytesSync([0, 1, 2, 3]);
    }
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
        viewportRenderProvider.overrideWith(FakeViewport.new),
      ],
    );
    addTearDown(c.dispose);
    c.listen(documentProvider, (_, _) {});
    vp = FakeViewport.of(c);
    await c.read(shotsNotifierProvider.notifier).addFiles([a, b]);
    for (final path in [b, a]) {
      c.read(activeShotPathProvider.notifier).set(path);
      c.read(documentProvider.notifier).apply(_withLocal);
    }
    c.read(selectedLocalIdProvider.notifier).set(_local);
    // Refreshes that Riverpod queued in this zone. The fake clock zone of the test cannot wait for
    // them.
    await pumpEventQueue();
  });

  /// Paints a stroke and runs [midway] in the middle of it.
  Future<void> paint(WidgetTester tester, Widget overlay, [void Function()? midway]) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox.fromSize(size: _size, child: overlay),
            ),
          ),
        ),
      ),
    );
    final g = await tester.startGesture(const Offset(100, 150), kind: PointerDeviceKind.mouse);
    for (var i = 0; i < 8; i++) {
      if (i == 4) midway?.call();
      await g.moveBy(const Offset(12, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await tester.pump();
    await g.removePointer();
    await tester.pump(const Duration(seconds: 2));
  }

  /// Number of strokes in local adjustments and retouch layers together.
  int strokesIn(String path) {
    final doc = c.read(shotsNotifierProvider.notifier).shotByPath(path)!.document!;
    return doc.retouchStrokes.length +
        doc.locals.single.components.whereType<BrushComponent>().fold(0, (n, b) => n + b.strokes.length);
  }

  for (final (name, overlay) in [
    ('local brush', const LocalMaskOverlay(imageDisplaySize: _size) as Widget),
    ('healing brush', const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.spotHeal)),
  ]) {
    testWidgets('$name: both photos are unchanged and the trace is gone', (tester) async {
      await paint(tester, overlay, () => c.read(activeShotPathProvider.notifier).set(b));
      expect(c.read(documentProvider).path, b);
      expect((strokesIn(a), strokesIn(b)), (0, 0));
      expect(vp.strokes.single.cancelled, isTrue);
      expect(vp.strokes.single.committed, isNull);
    });

    testWidgets('$name: committed as usual when the photo does not change', (tester) async {
      await paint(tester, overlay);
      expect((strokesIn(a), strokesIn(b)), (1, 0));
      expect(vp.strokes.single.committed, isNotNull);
    });
  }
}
