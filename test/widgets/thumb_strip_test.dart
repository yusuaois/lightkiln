// Format labels on the filmstrip: only files that are not RAW have one. They do not overlap the
// flag, the check mark of multi-select or the rating, and stay readable when multi-select dims the
// image. The file name appears after the mouse rests for a moment or on a long press, and a tap
// still selects.
import 'dart:ui' as ui;

import 'package:lightkiln/core/models/tethered_shot.dart';
import 'package:lightkiln/core/theme/app_theme.dart';
import 'package:lightkiln/widgets/app/format_label.dart';
import 'package:lightkiln/widgets/tether/tether_widgets.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/roboto.dart';

const _names = ['a.arw', 'b.jpg', 'c.JPEG', 'd.png', 'e.tif', 'f.webp', 'g.DNG', 'h.bmp'];
const _labels = {'b.jpg': 'JPG', 'c.JPEG': 'JPG', 'd.png': 'PNG', 'e.tif': 'TIFF', 'f.webp': 'WebP', 'h.bmp': 'BMP'};

void main() {
  final chosen = <String>[];
  setUp(chosen.clear);

  /// Every photo has five stars and a flag, and its image is pure white.
  Future<void> strip(WidgetTester tester, Axis axis, {bool multiSelect = false, double textScale = 1}) async {
    final vertical = axis == Axis.vertical;
    tester.view.physicalSize = (vertical ? const Size(96, 560) : const Size(980, 92)) * tester.view.devicePixelRatio;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    late ui.Image white;
    await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawPaint(Paint()..color = Colors.white);
      white = await recorder.endRecording().toImage(110, 70);
    });
    addTearDown(white.dispose);
    final shots = [
      for (final name in _names)
        TetheredShot(
          path: '/p/$name',
          filename: name,
          detectedAt: DateTime(2026),
          thumbnail: white,
          rating: 5,
          flag: ShotFlag.pick,
        ),
    ];
    await tester.pumpWidget(
      ProviderScope(
        child: MaterialApp(
          theme: appTheme(customColorScheme(0xFF888888)),
          home: Material(
            child: RepaintBoundary(
              child: TetherThumbStrip(
                shots: shots,
                activeShot: shots.first,
                onSelect: (shot) => chosen.add(shot.filename),
                multiSelectMode: multiSelect,
                axis: axis,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
  }

  /// The text and position of each label.
  Map<String, Rect> labels(WidgetTester tester) => {
    for (final e in find.byType(FormatLabel).evaluate())
      if (tester.getRect(find.byWidget(e.widget)) case final rect when !rect.isEmpty)
        (e.widget as FormatLabel).path.substring('/p/'.length): rect,
  };

  Finder inside(String name, Finder what) =>
      find.descendant(of: find.byWidgetPredicate((w) => w is FormatLabel && w.path == '/p/$name'), matching: what);

  for (final axis in Axis.values) {
    testWidgets('$axis: oldest first; files that are not RAW show their format, and RAW files do not', (tester) async {
      await strip(tester, axis);
      double along(Rect r) => axis == Axis.vertical ? r.top : r.left;
      final rects = labels(tester);
      expect(rects.keys.toList()..sort((a, b) => along(rects[a]!).compareTo(along(rects[b]!))), _labels.keys);
      for (final MapEntry(key: name, value: text) in _labels.entries) {
        expect(inside(name, find.text(text)), findsOneWidget, reason: name);
      }
      expect(find.text('RAW'), findsNothing);
    });

    for (final scale in [1.0, 2.0]) {
      testWidgets('$axis: does not overlap the flag, the check mark of multi-select or the rating, at font scale $scale', (tester) async {
        if (!await loadRoboto(tester)) return;
        await strip(tester, axis, multiSelect: true, textScale: scale);
        final others = [
          for (final f in [
            find.byIcon(Icons.flag),
            find.byIcon(Icons.star),
            find.byWidgetPredicate(
              (w) => w is Container && w.decoration is BoxDecoration && w.constraints?.maxWidth == 18,
            ),
          ])
            for (var i = 0; i < f.evaluate().length; i++) tester.getRect(f.at(i)),
        ];
        expect(others, hasLength(_names.length * 7));
        for (final MapEntry(key: name, value: rect) in labels(tester).entries) {
          expect(rect.width, greaterThan(20), reason: name);
          expect(others.where(rect.overlaps), isEmpty, reason: name);
        }
      });
    }
  }

  for (final axis in Axis.values) {
    Finder thumb(String name) =>
        find.ancestor(of: inside(name, find.byType(Text)), matching: find.byType(GestureDetector));

    testWidgets('$axis: the file name appears after the mouse rests for half a second, not when it passes over', (tester) async {
      await strip(tester, axis);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(thumb('b.jpg').first));
      addTearDown(mouse.removePointer);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('b.jpg'), findsNothing);
      await mouse.moveTo(tester.getCenter(thumb('d.png').first));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('b.jpg'), findsNothing);
      expect(find.text('d.png'), findsNothing);
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('d.png'), findsOneWidget);
      await mouse.down(tester.getCenter(thumb('d.png').first));
      await mouse.up();
      expect(chosen, ['d.png']);
      await tester.pump(const Duration(seconds: 2));
      expect(find.text('d.png'), findsNothing);
    });

    testWidgets('$axis: a long press shows the file name and does not select; a tap still selects', (tester) async {
      await strip(tester, axis, multiSelect: true);
      await tester.longPress(thumb('e.tif').first);
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('e.tif'), findsOneWidget);
      expect(chosen, isEmpty);
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('e.tif'), findsNothing);
      await tester.tap(thumb('e.tif').first);
      expect(chosen, ['e.tif']);
      await tester.pump(const Duration(seconds: 1));
    });
  }

  for (final axis in Axis.values) {
    group('$axis: follows the current photo', () {
      final shots = [
        for (var i = 0; i < 200; i++) TetheredShot(path: '/p/$i.jpg', filename: '$i.jpg', detectedAt: DateTime(2026)),
      ];

      Future<void> open(WidgetTester tester, int active) async {
        tester.view.physicalSize =
            (axis == Axis.vertical ? const Size(96, 560) : const Size(980, 92)) * tester.view.devicePixelRatio;
        addTearDown(tester.view.resetPhysicalSize);
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              home: Material(
                child: TetherThumbStrip(shots: shots, activeShot: shots[active], onSelect: (_) {}, axis: axis),
              ),
            ),
          ),
        );
        await tester.pump();
      }

      /// Completely visible.
      bool shown(WidgetTester tester, int i) {
        final thumb = inside('$i.jpg', find.byType(Text));
        if (thumb.evaluate().isEmpty) return false;
        final box = find.ancestor(of: thumb, matching: find.byType(GestureDetector)).first;
        final strip = tester.getRect(find.byType(TetherThumbStrip)), rect = tester.getRect(box);
        return strip.contains(rect.topLeft) && strip.contains(rect.bottomRight);
      }

      double offset(WidgetTester tester) => tester.state<ScrollableState>(find.byType(Scrollable)).position.pixels;

      testWidgets('visible from the start; scrolls to one that is outside; does not move for one that is visible', (tester) async {
        await open(tester, 150);
        expect(shown(tester, 150), isTrue);
        final at = offset(tester);
        for (final next in [149, 151]) {
          await open(tester, next);
          await tester.pump(const Duration(milliseconds: 300));
          expect(offset(tester), at, reason: '$next');
        }
        for (final next in [30, 199, 0]) {
          await open(tester, next);
          await tester.pump(const Duration(milliseconds: 300));
          expect(shown(tester, next), isTrue, reason: '$next');
        }
      });

      testWidgets('only partly visible at either end: scrolls to it', (tester) async {
        for (final step in [-1, 1]) {
          await open(tester, 100);
          await tester.pump(const Duration(milliseconds: 300));
          var next = 100;
          while (shown(tester, next)) {
            next += step;
          }
          expect(inside('$next.jpg', find.byType(Text)), findsOneWidget);
          await open(tester, next);
          await tester.pump(const Duration(milliseconds: 300));
          expect(shown(tester, next), isTrue, reason: '$next');
        }
      });

      testWidgets('arrow key held through one photo after another: follows all the time', (tester) async {
        await open(tester, 0);
        for (var i = 1; i < 60; i++) {
          await open(tester, i);
          await tester.pump(const Duration(milliseconds: 33));
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(shown(tester, 59), isTrue);
      });

      testWidgets('still moving after a fling: does not interfere', (tester) async {
        await open(tester, 100);
        await tester.fling(
          find.byType(TetherThumbStrip),
          axis == Axis.vertical ? const Offset(0, -200) : const Offset(-200, 0),
          3000,
        );
        await tester.pump(const Duration(milliseconds: 50));
        final at = offset(tester);
        await open(tester, 10);
        for (var i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect((offset(tester) - at).abs(), greaterThan(100));
        expect(shown(tester, 10), isFalse);
      });

      testWidgets('finger down, or wheel just used: does not interfere; follows as usual afterwards', (tester) async {
        await open(tester, 100);
        for (final (i, release) in [(10, (TestGesture g) => g.up()), (20, (TestGesture g) => g.cancel())]) {
          final at = offset(tester);
          final finger = await tester.startGesture(tester.getCenter(find.byType(TetherThumbStrip)));
          await open(tester, i);
          await tester.pump(const Duration(milliseconds: 300));
          expect(offset(tester), at);
          await release(finger);
          await open(tester, i + 100);
          await tester.pump(const Duration(milliseconds: 300));
          expect(shown(tester, i + 100), isTrue);
        }

        final at = offset(tester);
        final mouse = TestPointer(1, PointerDeviceKind.mouse)..hover(tester.getCenter(find.byType(TetherThumbStrip)));
        await tester.sendEventToBinding(mouse.scroll(const Offset(0, 40)));
        final rolled = offset(tester);
        expect(rolled, isNot(at));
        await open(tester, 20);
        await tester.pump(const Duration(milliseconds: 300));
        expect(offset(tester), rolled);
        await tester.pump(const Duration(seconds: 1));
        await open(tester, 30);
        await tester.pump(const Duration(milliseconds: 300));
        expect(shown(tester, 30), isTrue);
      });
    });
  }

  testWidgets('multi-select dims images that are not selected, but not the format label', (tester) async {
    if (!await loadRoboto(tester)) return;
    // The brightness of the text and of the image.
    Future<(int, int)> brightness() async {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.ancestor(of: find.byType(TetherThumbStrip), matching: find.byType(RepaintBoundary)).first,
      );
      final rect = labels(tester)['e.tif']!;
      final pixels = await tester.runAsync(() async {
        final image = await boundary.toImage();
        final bytes = await image.toByteData();
        final width = image.width;
        image.dispose();
        return (bytes!, width);
      });
      final (bytes, width) = pixels!;
      int at(double x, double y) => bytes.getUint8((y.floor() * width + x.floor()) * 4);
      var text = 0;
      for (var y = rect.top + 1; y < rect.bottom - 1; y++) {
        for (var x = rect.left + 1; x < rect.right - 1; x++) {
          text = at(x, y) > text ? at(x, y) : text;
        }
      }
      return (text, at(rect.center.dx, rect.bottom + 8));
    }

    await strip(tester, Axis.horizontal);
    final (text, photo) = await brightness();
    await strip(tester, Axis.horizontal, multiSelect: true);
    final (dimText, dimPhoto) = await brightness();
    expect(photo, 255);
    expect(dimPhoto, closeTo(255 * 0.65, 2));
    expect(text, greaterThan(200));
    expect(dimText, closeTo(text, 8));
  });
}
