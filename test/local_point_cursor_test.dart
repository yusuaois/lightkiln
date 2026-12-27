// The cursor: a ring of the brush size when painting, a crosshair for smart select and subject
// (black border, white lines, dot in the center, red for an exclude point of subject).
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/services/image/source_probe.dart';
import 'package:lightkiln/state/providers.dart';
import 'package:lightkiln/widgets/develop/sections/local/local_mask_overlay.dart';

import 'helpers/temp_dir.dart';

const _size = Size(400, 300);
const _grid = SourceInfo(800, 600);
const _localId = NodeId('l_brush');

void main() {
  late ProviderContainer c;
  late Directory dir;

  /// Deletes the temp folder at the end of the test, still inside the fake clock zone (see
  /// [deleteTempDirIn]).
  void testWithDir(String description, WidgetTesterCallback body) => testWidgets(description, (tester) async {
    await body(tester);
    await deleteTempDirIn(tester, dir);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_point_cursor_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith(
          (ref) => ref.watch(activeShotPathProvider) == null ? null : _grid,
        ),
      ],
    );
    c.listen(documentProvider, (_, _) {});
    addTearDown(() {
      SourceProbe.debugOverride = null;
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException catch (_) {}
    });
  });

  testWithDir('the brush has a ring, smart select and subject have a crosshair', (tester) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(
      EditDocument(
        source: _grid,
        locals: [
          LocalAdjustment(
            id: _localId,
            components: const [BrushComponent(id: NodeId('c_brush'))],
            effect: ParamsEffect(LocalParamValues(const {'exposure': 1})),
          ),
        ],
      ),
    );
    c.read(selectedLocalIdProvider.notifier).set(_localId);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: c,
        child: const MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(width: 400, height: 300, child: LocalMaskOverlay(imageDisplaySize: _size)),
            ),
          ),
        ),
      ),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(100, 100));
    addTearDown(mouse.removePointer);

    LocalMaskOverlayPainter painter() =>
        tester
                .widget<CustomPaint>(
                  find.descendant(of: find.byType(LocalMaskOverlay), matching: find.byType(CustomPaint)),
                )
                .painter!
            as LocalMaskOverlayPainter;

    Future<void> hover(Offset at) async {
      await mouse.moveTo(at);
      await tester.pump();
    }

    final n = c.read(brushSettingsProvider.notifier);
    await hover(const Offset(120, 110));
    expect(painter().cursor, const Offset(120, 110));
    expect(painter().cursorStyle, LocalCursorStyle.brushRing);

    n.setMode(BrushMode.wand);
    await hover(const Offset(130, 110));
    expect(painter().cursorStyle, LocalCursorStyle.crosshair);
    expect(painter().negativePoint, isFalse);

    n.setMode(BrushMode.subject);
    await hover(const Offset(140, 110));
    expect(painter().cursorStyle, LocalCursorStyle.crosshair);
    n.setSamNegative(true);
    await hover(const Offset(150, 110));
    expect(painter().negativePoint, isTrue);
  });

  test('crosshair: a horizontal and a vertical line and a dot in the center, empty on the diagonals', () async {
    const at = Offset(20.5, 20.5); // The lines lie on pixel centers.
    final rec = ui.PictureRecorder();
    drawPointCrosshair(Canvas(rec), at, const Color(0xFFFF0000));
    final img = await rec.endRecording().toImage(40, 40);
    final bd = await img.toByteData(format: ui.ImageByteFormat.rawRgba);
    final px = bd!.buffer.asUint8List();
    Uint8List at4(int x, int y) => px.sublist((y * 40 + x) * 4, (y * 40 + x) * 4 + 4);
    // On the arms, 8 px from the center: white.
    for (final q in [at4(28, 20), at4(12, 20), at4(20, 28), at4(20, 12)]) {
      expect(q[3], greaterThan(200));
      expect(q[0], greaterThan(200));
      expect(q[1], greaterThan(200));
    }
    // Center: red dot.
    expect(at4(20, 20)[0], greaterThan(200));
    expect(at4(20, 20)[1], lessThan(60));
    // Diagonal: empty.
    expect(at4(26, 26)[3], 0);
    // Beyond the arms, 11 px long: empty.
    expect(at4(20 + kCrosshairArm.toInt() + 3, 20)[3], 0);
    img.dispose();
  });
}
