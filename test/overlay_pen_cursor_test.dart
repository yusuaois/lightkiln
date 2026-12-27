// The cursor of a pen disappears once the pen is gone. A pen that leaves the sensing range sends no
// event, and `MouseRegion.onExit` does not come. So a cursor that comes from pen hover or move
// events is hidden after about 150 ms without a new one. The mouse is not affected.
//
// For both overlays, with real controls and synthetic events, and again in stylus mode:
// - After the last hover event the cursor stays for less than 150 ms, and as long as hover events
//   keep coming.
// - The cursor of a resting mouse stays.
// - A pen held still during a stroke keeps the cursor, which goes 150 ms after the release.
// - In stylus mode a finger shows no cursor, since it does not enter the overlay.
// - Otherwise a finger shows the cursor while it is down. Only clone and heal keep it afterwards.

import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lightkiln/core/document/document.dart';
import 'package:lightkiln/core/geometry/vec.dart';
import 'package:lightkiln/retouch/retouch_overlay.dart';
import 'package:lightkiln/retouch/retouch_tool_state.dart';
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

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sidecar_enabled': false});
    SourceProbe.debugClear();
    SourceProbe.debugOverride = (_) async => _grid;
    dir = Directory.systemTemp.createTempSync('lightkiln_pen_cursor_');
    c = ProviderContainer(
      overrides: [
        activeSourceInfoProvider.overrideWith((ref) => ref.watch(activeShotPathProvider) == null ? null : _grid),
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

  Future<void> open(WidgetTester tester, EditDocument doc) async {
    await tester.runAsync(() async {
      final path = p.join(dir.path, 'a.jpg');
      File(path).writeAsBytesSync([0, 1, 2, 3]);
      await c.read(shotsNotifierProvider.notifier).addFiles([path]);
    });
    c.read(documentProvider.notifier).applyLoaded(doc);
  }

  Widget host(Widget overlay) => UncontrolledProviderScope(
    container: c,
    child: MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox.fromSize(size: _size, child: overlay),
        ),
      ),
    ),
  );

  CustomPainter painterOf(WidgetTester tester, Type overlay) => tester
      .widget<CustomPaint>(find.descendant(of: find.byType(overlay), matching: find.byType(CustomPaint)).last)
      .painter!;

  /// The same cases for both overlays. [cursorOf] reads the cursor position from the painter.
  /// [stylusMode] turns stylus mode on first.
  void cases(
    String name,
    Future<void> Function(WidgetTester tester) pumpOverlay,
    Offset? Function(WidgetTester tester) cursorOf, {
    bool stylusMode = false,
  }) {
    Future<void> pump(WidgetTester tester) async {
      if (stylusMode) await tester.runAsync(() => c.read(stylusModeProvider.notifier).set(true));
      await pumpOverlay(tester);
    }

    group(name, () {
      testWithDir('pen hover without further events: the cursor disappears after 150 ms', (tester) async {
        await pump(tester);
        final pen = await tester.createGesture(kind: PointerDeviceKind.stylus);
        await pen.addPointer(location: const Offset(60, 60));
        await pen.moveTo(const Offset(120, 110));
        await tester.pump();
        expect(cursorOf(tester), const Offset(120, 110));
        await tester.pump(const Duration(milliseconds: 100));
        expect(cursorOf(tester), const Offset(120, 110), reason: 'less than 150 ms: still there');
        await tester.pump(const Duration(milliseconds: 60));
        expect(cursorOf(tester), isNull, reason: '150 ms without a pen event: hidden');
        // The pen comes near again: the cursor is back.
        await pen.moveTo(const Offset(130, 115));
        await tester.pump();
        expect(cursorOf(tester), const Offset(130, 115));
        await tester.pump(const Duration(milliseconds: 200));
      });

      testWithDir('as long as pen hover events keep coming, the cursor stays', (tester) async {
        await pump(tester);
        final pen = await tester.createGesture(kind: PointerDeviceKind.stylus);
        await pen.addPointer(location: const Offset(60, 60));
        for (var i = 0; i < 6; i++) {
          final at = Offset(100.0 + 3 * i, 100);
          await pen.moveTo(at);
          await tester.pump(const Duration(milliseconds: 100));
          expect(cursorOf(tester), at, reason: '100 ms after hover event $i');
        }
        await tester.pump(const Duration(milliseconds: 200));
        expect(cursorOf(tester), isNull);
      });

      testWithDir('the cursor of a mouse that stops moving stays', (tester) async {
        await pump(tester);
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: const Offset(60, 60));
        addTearDown(mouse.removePointer);
        await mouse.moveTo(const Offset(120, 110));
        await tester.pump();
        expect(cursorOf(tester), const Offset(120, 110));
        await tester.pump(const Duration(seconds: 2));
        expect(cursorOf(tester), const Offset(120, 110), reason: 'the mouse is not affected');
        // Pen first, then mouse: the timer left by the pen does not hide the mouse cursor.
        final pen = await tester.createGesture(kind: PointerDeviceKind.stylus, pointer: 7);
        await pen.addPointer(location: const Offset(60, 60));
        await pen.moveTo(const Offset(200, 200));
        await tester.pump(const Duration(milliseconds: 50));
        await mouse.moveTo(const Offset(140, 120));
        await tester.pump(const Duration(milliseconds: 400));
        expect(cursorOf(tester), const Offset(140, 120));
      });

      testWithDir('a pen held down without moving keeps the cursor, which disappears 150 ms after the release', (tester) async {
        await pump(tester);
        final pen = await tester.createGesture(kind: PointerDeviceKind.stylus);
        await pen.down(const Offset(100, 150), timeStamp: const Duration(milliseconds: 1000));
        await tester.pump();
        await pen.moveBy(const Offset(20, 0), timeStamp: const Duration(milliseconds: 1008));
        await tester.pump();
        expect(cursorOf(tester), const Offset(120, 150));
        // Held still for 400 ms: the stroke has not ended, so the cursor stays.
        await tester.pump(const Duration(milliseconds: 400));
        expect(cursorOf(tester), const Offset(120, 150), reason: 'the pen is still down');
        await pen.up(timeStamp: const Duration(milliseconds: 1500));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 160));
        expect(cursorOf(tester), isNull, reason: '150 ms after the release without a pen event: hidden');
        await tester.pump(const Duration(seconds: 1));
      });

      if (stylusMode) {
        testWithDir('finger down and drag: no cursor, since fingers do not enter the overlay; pen hover works as usual afterwards', (tester) async {
          await pump(tester);
          final finger = await tester.startGesture(const Offset(100, 150), kind: PointerDeviceKind.touch);
          await tester.pump();
          for (var i = 0; i < 5; i++) {
            await finger.moveBy(const Offset(8, 0));
            await tester.pump(const Duration(milliseconds: 8));
          }
          expect(cursorOf(tester), isNull);
          await finger.up();
          await tester.pump();
          expect(cursorOf(tester), isNull);
          final pen = await tester.createGesture(kind: PointerDeviceKind.stylus, pointer: 9);
          await pen.addPointer(location: const Offset(60, 60));
          await pen.moveTo(const Offset(120, 110));
          await tester.pump();
          expect(cursorOf(tester), const Offset(120, 110));
          await tester.pump(const Duration(milliseconds: 200));
          expect(cursorOf(tester), isNull);
        });
      } else {
        testWithDir('a finger shows the cursor only while it is down', (tester) async {
          await pump(tester);
          var finger = await tester.startGesture(const Offset(100, 150), kind: PointerDeviceKind.touch);
          await tester.pump();
          expect(cursorOf(tester), const Offset(100, 150));
          await finger.up();
          await tester.pump();
          expect(cursorOf(tester), isNull, reason: 'after a tap');

          finger = await tester.startGesture(const Offset(100, 150), kind: PointerDeviceKind.touch);
          for (var i = 0; i < 5; i++) {
            await finger.moveBy(const Offset(10, 0));
            await tester.pump(const Duration(milliseconds: 8));
          }
          expect(cursorOf(tester), const Offset(150, 150));
          await finger.up();
          await tester.pump();
          expect(cursorOf(tester), isNull, reason: 'after a stroke');
          await tester.pump(const Duration(seconds: 1));
        });
      }
    });
  }

  cases(
    'local adjustment',
    (tester) async {
      await open(
        tester,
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
      c.read(maskOverlayVisibleProvider.notifier).set(false);
      await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _size)));
    },
    (tester) => (painterOf(tester, LocalMaskOverlay) as LocalMaskOverlayPainter).cursor,
  );

  cases(
    'retouch tool (spot heal)',
    (tester) async {
      await open(tester, const EditDocument(source: _grid));
      await tester.pumpWidget(host(const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.spotHeal)));
    },
    (tester) => (painterOf(tester, RetouchOverlay) as RetouchOverlayPainter).cursor,
  );

  testWithDir('spot heal: a pinch leaves no cursor', (tester) async {
    await open(tester, const EditDocument(source: _grid));
    const overlay = RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.spotHeal);
    await tester.pumpWidget(host(InteractiveViewer(panEnabled: false, child: overlay)));
    Offset? cursor() => (painterOf(tester, RetouchOverlay) as RetouchOverlayPainter).cursor;
    final finger = await tester.startGesture(const Offset(100, 150), kind: PointerDeviceKind.touch);
    await tester.pump();
    expect(cursor(), const Offset(100, 150));
    final second = await tester.startGesture(const Offset(200, 150), kind: PointerDeviceKind.touch, pointer: 9);
    await tester.pump();
    expect(cursor(), isNull);
    await second.up();
    await finger.up();
    await tester.pump(const Duration(seconds: 1));
  });

  testWithDir('clone stamp: the cursor of a finger stays, next to the source mark', (tester) async {
    await open(tester, const EditDocument(source: _grid));
    c.read(retouchToolProvider.notifier).setSource(const Vec2(200, 200));
    await tester.pumpWidget(host(const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.clone)));
    final finger = await tester.startGesture(const Offset(150, 150), kind: PointerDeviceKind.touch);
    for (var i = 0; i < 5; i++) {
      await finger.moveBy(const Offset(10, 0));
      await tester.pump(const Duration(milliseconds: 8));
    }
    await finger.up();
    await tester.pump();
    final painter = painterOf(tester, RetouchOverlay) as RetouchOverlayPainter;
    expect(painter.cursor, const Offset(200, 150));
    expect(painter.source, isNotNull);
    await tester.pump(const Duration(seconds: 1));
  });

  cases(
    'local adjustment (stylus mode)',
    (tester) async {
      await open(
        tester,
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
      c.read(maskOverlayVisibleProvider.notifier).set(false);
      await tester.pumpWidget(host(const LocalMaskOverlay(imageDisplaySize: _size)));
    },
    (tester) => (painterOf(tester, LocalMaskOverlay) as LocalMaskOverlayPainter).cursor,
    stylusMode: true,
  );

  cases(
    'retouch tool (spot heal, stylus mode)',
    (tester) async {
      await open(tester, const EditDocument(source: _grid));
      await tester.pumpWidget(host(const RetouchOverlay(imageDisplaySize: _size, tool: RetouchToolKind.spotHeal)));
    },
    (tester) => (painterOf(tester, RetouchOverlay) as RetouchOverlayPainter).cursor,
    stylusMode: true,
  );
}
